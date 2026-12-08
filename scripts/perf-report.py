#!/usr/bin/env python3
"""Compare measured Simulator metrics with a baseline from the same toolchain and device."""
import argparse
import json
import math
import statistics
from pathlib import Path
from verification import EVIDENCE, ROOT, atomic_json, docs_root, execution_environment, input_digests, matching_inputs


def measurements(data):
    rows = []
    for test in data:
        for run in test['testRuns']:
            for metric in run['metrics']:
                values = metric['measurements']
                if not values or not all(isinstance(v, (float, int)) and math.isfinite(v) for v in values):
                    raise ValueError('Metric has no finite samples')
                rows.append({'test': test['testIdentifier'], 'device': run['device']['deviceId'],
                             'metric': metric.get('identifier', metric['displayName']),
                             'unit': metric['unitOfMeasurement'], 'samples': len(values),
                             'mean': statistics.mean(values), 'minimum': min(values), 'maximum': max(values)})
    return rows


def compare(current, baseline, tolerance):
    old = {(r['test'], r['device'], r['metric'], r['unit']): r for r in baseline}
    if not current or len(current) != len(old):
        return False
    return all((r['test'], r['device'], r['metric'], r['unit']) in old and
               r['mean'] <= old[(r['test'], r['device'], r['metric'], r['unit'])]['mean'] * (1 + tolerance / 100)
               for r in current)


def main():
    docs = docs_root(ROOT)
    default_baseline = (docs / 'evidence/performance-baseline.json') if docs else (ROOT / '.build/performance-baseline.json')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--baseline', type=Path, default=default_baseline)
    parser.add_argument('--record-baseline', action='store_true')
    parser.add_argument('--tolerance-percent', type=float, default=10)
    args = parser.parse_args()
    if not math.isfinite(args.tolerance_percent) or args.tolerance_percent < 0:
        parser.error('tolerance must be finite and nonnegative')
    evidence = json.loads((EVIDENCE / 'Roost-Perf.json').read_text())
    environment = execution_environment('iOS Simulator')
    if not evidence['passed'] or not evidence.get('inputsUnchanged') \
            or not matching_inputs(evidence, input_digests()) or evidence.get('environment') != environment:
        raise SystemExit('FAIL: no successful performance run for the current inputs and actual environment')
    metrics = ROOT / Path(evidence['runs'][0]['artifact']).with_name('app-metrics.json')
    if not metrics.exists():
        raise SystemExit('BLOCKED: raw metrics were cleaned; repeat the authorized performance run before comparison')
    rows = measurements(json.loads(metrics.read_text()))
    if not rows:
        raise SystemExit('FAIL: test passed but recorded no performance measurements')
    report = {**{key: evidence[key] for key in ['sourceDigest', 'specDigest', 'mappingDigest']},
              'environment': environment, 'toolchain': evidence['toolchain'],
              'scope': 'iOS Simulator: shell launch, launch with a cached synthetic home (FirstTimelineRows from app init) and synthetic scrolling duration; not real-device acceptance or hitch ratios',
              'measurements': rows, 'tolerancePercent': args.tolerance_percent}
    if args.record_baseline:
        atomic_json(args.baseline, report)
        report['result'] = 'baseline_recorded'
    else:
        if not args.baseline.exists():
            raise SystemExit('BLOCKED: no baseline; review current samples before recording one')
        baseline = json.loads(args.baseline.read_text())
        if baseline.get('environment') != environment:
            raise SystemExit('BLOCKED: toolchain, SDK or runtime changed; baseline is not comparable')
        if {r['device'] for r in baseline['measurements']} != {r['device'] for r in rows}:
            raise SystemExit('BLOCKED: baseline belongs to another Simulator; review current samples before recording a new baseline')
        report['result'] = 'passed' if compare(rows, baseline['measurements'], args.tolerance_percent) else 'failed'
    atomic_json(EVIDENCE / 'performance-current.json', report)
    print(json.dumps(report, indent=2))
    if report['result'] == 'failed':
        raise SystemExit(1)


if __name__ == '__main__':
    main()
