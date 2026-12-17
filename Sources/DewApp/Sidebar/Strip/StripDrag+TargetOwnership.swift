import AppKit

extension StripDrag {
  var carriedPillStepsAside: Bool {
    overMainCreate || holdsRow
  }

  func reportPillPinTargets(cell: CGRect?, rule: CGRect?) {
    let enteredCell = newPinHit(cell, replacing: pinCellTarget, dx: -2, dy: -7)
    let enteredRule = newPinHit(rule, replacing: pinnedRuleHit)
    pinCellTarget = cell
    pinnedRuleHit = rule
    if enteredCell || enteredRule { trackNewPinTarget() }
  }

  func reportTrailingPin(_ frame: CGRect?) {
    let entered = newPinHit(frame, replacing: pinTarget, dx: -4, dy: -7)
    pinTarget = frame
    if entered { trackNewPinTarget() }
  }

  func reportSectionFrames(main: CGRect?, stuckSection: CGRect?, pin: CGRect?) {
    let entered = newPinHit(pin, replacing: pinLabel)
    mainLabel = main
    stuckSectionLabel = stuckSection
    pinLabel = pin
    if entered { trackNewPinTarget() }
  }

  private func newPinHit(_ frame: CGRect?, replacing oldFrame: CGRect?, dx: CGFloat = 0, dy: CGFloat = 0) -> Bool {
    frame != oldFrame && frame?.insetBy(dx: dx, dy: dy).contains(pointer) == true
      && oldFrame?.insetBy(dx: dx, dy: dy).contains(pointer) != true
  }

  /// Track a Pin target that appeared at the entry point once its layout has published the frames (2026-12-07).
  private func trackNewPinTarget() {
    guard isDragging, pinnable, let lift = activeLiftID else { return }
    UpdateCycle.shared.enqueue { [weak self] in
      guard let self, self.activeLiftID == lift else { return }
      self.retrack(scrolled: false)
    }
  }
}
