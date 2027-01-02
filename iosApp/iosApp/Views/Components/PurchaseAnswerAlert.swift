import SwiftUI

/// Why the user's own tap on Subscribe brought no plan
/// (`StoreKitService.purchaseAnswer`). Attached once, in BirdoVPNApp, so it is
/// read on whichever screen the purchase ends, and not before the sign-in
/// sheet has gone (`AnswerMoment`).
struct PurchaseAnswerAlert: ViewModifier {
    @EnvironmentObject private var store: StoreKitService
    @EnvironmentObject private var authVM: AuthViewModel
    @State private var moment = AnswerMoment()

    func body(content: Content) -> some View {
        let mayShow = moment.mayShow(sheetIsOpen: authVM.isPresentingSignIn)
        return content
            .alert(store.purchaseAnswer?.title ?? "",
                   isPresented: Binding(
                       get: { mayShow && store.purchaseAnswer != nil },
                       set: { presented in
                           if !presented { store.purchaseAnswer = nil }
                       }),
                   presenting: store.purchaseAnswer,
                   actions: { _ in
                       Button("Manage subscription") { SystemOpen.manageSubscriptions() }
                       Button("OK", role: .cancel) {}
                   },
                   message: { answer in
                       Text(answer.text)
                   })
            .task(id: authVM.isPresentingSignIn) {
                moment.sheetChanged(isOpen: authVM.isPresentingSignIn)
                guard moment.isClosing else { return }
                try? await Task.sleep(for: .seconds(AnswerMoment.pause))
                // Cancelled: the sheet is back, or the window has closed.
                guard !Task.isCancelled else { return }
                moment.pauseIsOver()
            }
    }
}
