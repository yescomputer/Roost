#if canImport(UIKit)
  import RoostDomain
  import SwiftUI

  /// The poll's length as one row of days, hours and minutes, each value naming its unit; the
  /// menus go under the title at accessibility sizes, where one row would not fit.
  struct ComposerPollDurationFields: View {
    let model: ComposerModel
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
      if let duration = model.pollDuration {
        let layout =
          dynamicType.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
          : AnyLayout(HStackLayout(spacing: 8))
        layout {
          title
          if !dynamicType.isAccessibilitySize { Spacer(minLength: 0) }
          picker("Days", component: .days, duration: duration, id: "composer-poll-days")
          picker("Hours", component: .hours, duration: duration, id: "composer-poll-hours")
          picker("Minutes", component: .minutes, duration: duration, id: "composer-poll-minutes")
        }
        .frame(minHeight: ReadingStyle.minimumTap)
      } else if let poll = model.poll {
        title
        Text("Duration: \(poll.durationMinutes) minutes")
        Button("Reset poll duration") {
          model.setPollDuration(totalMinutes: PollDuration.defaultMinutes)
        }
        .accessibilityIdentifier("composer-reset-poll-duration")
      }
    }

    private var title: some View {
      ComposerFieldTitle(Text("Poll length"))
        .accessibilityIdentifier("composer-poll-duration")
    }

    private func picker(
      _ title: LocalizedStringKey, component: PollDuration.Component,
      duration: PollDuration, id: String
    ) -> some View {
      let values = duration.values(for: component)
      return Picker(
        title,
        selection: Binding(
          get: { model.pollDuration?.value(for: component) ?? duration.value(for: component) },
          set: { model.setPollDuration(component, to: $0) })
      ) {
        ForEach(values, id: \.self) { value in
          Text(verbatim: Self.text(value, component: component)).tag(value)
        }
      }
      .pickerStyle(.menu).labelsHidden().fixedSize()
      .disabled(!model.canEditPoll || values.lowerBound == values.upperBound)
      .accessibilityIdentifier(id)
    }

    /// The value with its unit, as the system writes a short duration (zero included).
    static func text(_ value: Int, component: PollDuration.Component) -> String {
      let (seconds, unit): (Int64, Duration.UnitsFormatStyle.Unit) =
        switch component {
        case .days: (Int64(value) * 86_400, .days)
        case .hours: (Int64(value) * 3_600, .hours)
        case .minutes: (Int64(value) * 60, .minutes)
        }
      return HanNumberSpacing.spaced(
        Duration.seconds(seconds).formatted(
          .units(allowed: [unit], width: .abbreviated, zeroValueUnits: .show(length: 1))))
    }
  }
#endif
