import Foundation
import RoostIdentity
import SwiftUI
import Testing
import UIKit

@testable import RoostUI

@Suite(.serialized) @MainActor struct SearchRefinementFormTests {
  @Test func textAndNumericInputsHavePromptsWithoutInflatingFormRows() async throws {
    let scene = try #require(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let previous = scene.keyWindow
    let window = UIWindow(windowScene: scene)
    var draft = SearchRefinement(term: "SYNTHETIC words")
    draft.minimumReplies = "123"
    let host = UIHostingController(
      rootView: SearchRefinementView(
        draft: draft,
        owner: AccountRef(id: AccountID(userID: "SYNTHETIC-form"), sessionGeneration: 1),
        source: nil, apply: { _, _ in }
      ).environment(\.locale, Locale(identifier: "en_US"))
        .environment(\.dynamicTypeSize, .large))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func descendants<T: UIView>(_ type: T.Type, in view: UIView) -> [T] {
      (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants(type, in: $0) }
    }
    func field(_ text: String) -> UITextField? {
      descendants(UITextField.self, in: host.view).first { $0.text == text && $0.bounds.height > 0 }
    }
    func checkRow(_ input: UITextField) throws {
      var ancestor = input.superview
      while ancestor != nil, !(ancestor is UICollectionViewCell) { ancestor = ancestor?.superview }
      let cell = try #require(ancestor as? UICollectionViewCell)
      #expect(cell.bounds.height >= 44 && cell.bounds.height <= 56)
      #expect(
        input.placeholder?.isEmpty == false || input.attributedPlaceholder?.string.isEmpty == false)
    }
    try await waitForNativeFrame { field("SYNTHETIC words")?.bounds.height ?? 0 > 0 }
    try checkRow(#require(field("SYNTHETIC words")))
    let list = try #require(descendants(UICollectionView.self, in: host.view).first)
    for _ in 0..<10 where field("123") == nil {
      let bottom = max(
        0, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
      list.setContentOffset(
        CGPoint(x: 0, y: min(bottom, list.contentOffset.y + list.bounds.height * 0.6)),
        animated: false)
      list.layoutIfNeeded()
      try await nextNativeFrame()
    }
    let numeric = try #require(field("123"))
    try checkRow(numeric)
    #expect(numeric.keyboardType == .numberPad)
  }
}
