import Foundation

#if canImport(WebKit)
  public import WebKit
#endif

/// Native feedback messages emitted by the embedded sign-in page helpers.
public nonisolated enum WebLoginFeedbackMessage: Sendable, Equatable {
  case passkeyUnavailable
  case landing(Bool)
}

/// Page adaptation scripts injected into the isolated sign-in `WKWebView` to handle WebKit-specific
/// input, viewport, passkey, and landing-transition issues without altering authentication state.
public nonisolated enum WebLoginScripts {
  public static let feedbackHandlerName = "roostLoginFeedback"

  public static func parseFeedback(_ body: Any) -> WebLoginFeedbackMessage? {
    guard let dictionary = body as? [String: Any],
      let kind = dictionary["kind"] as? String
    else { return nil }
    switch kind {
    case "passkeyUnavailable":
      return .passkeyUnavailable
    case "landing":
      guard let landing = dictionary["landing"] as? Bool else { return nil }
      return .landing(landing)
    default:
      return nil
    }
  }

  /// Protects CJK/IME composition inside WebKit so intermediate marked text does not corrupt
  /// React-controlled sign-in fields.
  public static let compositionProtection = """
    (() => {
      if (!/^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(location.hostname)) return;
      if (window.__roostLoginCompositionProtection) return;
      window.__roostLoginCompositionProtection = true;
      const composing = new WeakSet();
      document.addEventListener('compositionstart', event => composing.add(event.target), true);
      document.addEventListener('input', event => {
        if (event.inputType === 'insertFromComposition') {
          composing.delete(event.target);
          return;
        }
        if (event.isComposing || composing.has(event.target)) {
          event.stopImmediatePropagation();
        }
      }, true);
      document.addEventListener('compositionend', event => {
        if (!composing.delete(event.target)) return;
        event.target.dispatchEvent(new InputEvent('input', {
          bubbles: true, composed: true, inputType: 'insertText', data: event.data
        }));
      }, true);
      document.addEventListener('blur', event => composing.delete(event.target), true);
    })();
    """

  /// Keeps the focused sign-in field centered inside the visual viewport when the keyboard appears
  /// or resizes.
  public static let focusVisibility = """
    (() => {
      if (!/^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(location.hostname)) return;
      if (window.__roostLoginFocusVisibility) return;
      window.__roostLoginFocusVisibility = true;
      let pending;
      function reveal() {
        const field = document.activeElement;
        if (!field || !field.matches('input, textarea, [contenteditable="true"]')) return;
        const rect = field.getBoundingClientRect();
        const viewport = window.visualViewport;
        const top = viewport ? viewport.offsetTop : 0;
        const bottom = top + (viewport ? viewport.height : window.innerHeight);
        if (rect.top < top + 16 || rect.bottom > bottom - 24) {
          field.scrollIntoView({block: 'center', inline: 'nearest', behavior: 'instant'});
        }
      }
      function schedule() {
        requestAnimationFrame(reveal);
        clearTimeout(pending);
        pending = setTimeout(reveal, 350);
      }
      document.addEventListener('focusin', schedule, true);
      window.addEventListener('resize', schedule);
      if (window.visualViewport) window.visualViewport.addEventListener('resize', schedule);
    })();
    """

  /// Configures username/email sign-in fields with email keyboard traits and disables
  /// autocapitalize/autocorrect/spellcheck without touching password or OTP inputs.
  public static let keyboardPreference = """
    (() => {
      if (!/^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(location.hostname)) return;
      if (window.__roostLoginKeyboardPreference) return;
      window.__roostLoginKeyboardPreference = true;
      const selector = 'input[autocomplete="username"], input[autocomplete="email"], input[type="email"], input[name="text"]';
      function configure(root) {
        const fields = root && root.matches && root.matches(selector) ? [root] : [];
        if (root && root.querySelectorAll) fields.push(...root.querySelectorAll(selector));
        for (const field of fields) {
          if (field.type === 'password' || field.type === 'tel' ||
              field.autocomplete === 'one-time-code' || /^(numeric|decimal|tel)$/.test(field.inputMode)) continue;
          if (field.inputMode !== 'email') field.inputMode = 'email';
          field.setAttribute('autocapitalize', 'none');
          field.setAttribute('autocorrect', 'off');
          field.spellcheck = false;
        }
      }
      configure(document);
      new MutationObserver(records => {
        for (const record of records) {
          for (const node of record.addedNodes) configure(node);
        }
      }).observe(document.documentElement || document, {childList: true, subtree: true});
      document.addEventListener('focusin', event => configure(event.target), true);
    })();
    """

  /// Observes explicit WebAuthn passkey requests that fail in embedded WebKit and notifies the
  /// host UI so the user sees actionable guidance to use a password or verification code.
  public static let verificationFeedback = """
    (() => {
      const host = location.hostname.toLowerCase();
      const isX = /^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(host);
      const isApple = ['appleid.apple.com', 'idmsa.apple.com', 'account.apple.com'].includes(host);
      if ((!isX && !isApple) || window.__roostLoginVerificationFeedback) return;
      window.__roostLoginVerificationFeedback = true;
      function report(kind) {
        try { window.webkit.messageHandlers.roostLoginFeedback.postMessage({kind}); } catch (_) {}
      }
      if (window.CredentialsContainer && CredentialsContainer.prototype.get) {
        const originalGet = CredentialsContainer.prototype.get;
        CredentialsContainer.prototype.get = function(options) {
          const explicitPasskey = options && options.publicKey && options.mediation !== 'conditional';
          function failed(error) {
            if (explicitPasskey && error && ['NotAllowedError', 'NotSupportedError', 'SecurityError'].includes(error.name)) {
              report('passkeyUnavailable');
            }
            throw error;
          }
          try {
            const result = originalGet.apply(this, arguments);
            return explicitPasskey && result && typeof result.catch === 'function'
              ? result.catch(failed) : result;
          } catch (error) {
            failed(error);
          }
        };
      }
    })();
    """

  /// Hides the web home document the moment X's client router lands on `/home` after login so the
  /// web feed never flashes while Roost captures cookies and transitions to the native shell.
  public static let landingGuard = """
    (() => {
      if (!/^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(location.hostname)) return;
      if (window.__roostLoginLandingGuard) return;
      window.__roostLoginLandingGuard = true;
      let hidden = false;
      function isLanding(url) {
        return url.protocol === 'https:' && /^(www\\.|mobile\\.)?(x|twitter)\\.com$/.test(url.hostname) &&
          (url.pathname === '/home' || url.pathname === '/home/');
      }
      function apply() {
        const root = document.documentElement;
        if (!root) return;
        if (hidden) root.style.setProperty('visibility', 'hidden', 'important');
        else root.style.removeProperty('visibility');
      }
      function update(rawURL) {
        let next = false;
        try { next = isLanding(new URL(rawURL || location.href, location.href)); } catch (_) {}
        hidden = next;
        apply();
        try { window.webkit.messageHandlers.roostLoginFeedback.postMessage({kind: 'landing', landing: hidden}); } catch (_) {}
      }
      for (const name of ['pushState', 'replaceState']) {
        const original = history[name];
        if (typeof original !== 'function') continue;
        history[name] = function(state, title, url) {
          if (url != null) {
            try {
              if (isLanding(new URL(url, location.href))) {
                hidden = true;
                apply();
              }
            } catch (_) {}
          }
          const result = original.apply(this, arguments);
          update(location.href);
          return result;
        };
      }
      window.addEventListener('popstate', () => update(location.href));
      if (isLanding(new URL(location.href))) update(location.href);
    })();
    """

  #if canImport(WebKit)
    @MainActor public static func install(
      on controller: WKUserContentController, includeLandingGuard: Bool
    ) {
      controller.addUserScript(
        WKUserScript(
          source: compositionProtection, injectionTime: .atDocumentStart, forMainFrameOnly: false))
      controller.addUserScript(
        WKUserScript(
          source: verificationFeedback, injectionTime: .atDocumentStart, forMainFrameOnly: false))
      if includeLandingGuard {
        controller.addUserScript(
          WKUserScript(
            source: landingGuard, injectionTime: .atDocumentStart, forMainFrameOnly: true))
      }
      controller.addUserScript(
        WKUserScript(
          source: focusVisibility, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
      controller.addUserScript(
        WKUserScript(
          source: keyboardPreference, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
    }
  #endif
}
