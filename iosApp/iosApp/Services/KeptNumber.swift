import Foundation

// The account number of an anonymous account whose sign-in ran out.
//
// It is kept in a keychain item of its own, so that nothing takes it for the
// number of the account that is signed in. It goes when somebody signs in, and
// not before that account is stored.
//
// Foundation only, compiled into the app and BirdoVPNTests (project.yml).
// AuthViewModel asks; KeptNumberTests runs it.
enum KeptNumber {
    // MARK: Where it is

    /// Moves the number of a sign-in that is over into its own item.
    /// - Returns: the number to offer, this one or one that was kept before.
    static func keep(in store: any TokenPairStore) -> String? {
        guard let number = usable(store.hostLookup(.anonymousId)) else {
            return usable(store.hostLookup(.keptAnonymousId))
        }
        // Not stored: it stays where it was, and the next start moves it.
        if put(number, in: store) { store.deleteHostData(.anonymousId) }
        return number
    }

    /// - Returns: whether it reads back.
    @discardableResult
    static func put(_ number: String, in store: any TokenPairStore) -> Bool {
        store.replaceHostData(Data(number.utf8), for: .keptAnonymousId)
            && usable(store.hostLookup(.keptAnonymousId)) == number
    }

    /// Somebody has signed in, and the sign-in is stored. An anonymous account
    /// takes the kept number's place as soon as its own number is stored.
    static func signedIn(isAnonymous: Bool, in store: any TokenPairStore) {
        guard !isAnonymous || usable(store.hostLookup(.anonymousId)) != nil else { return }
        store.deleteHostData(.keptAnonymousId)
    }

    // MARK: Before a new account

    enum NewAccount: Equatable, Sendable {
        case allowed
        /// A number is stored that is not offered yet.
        case numberIsStored
        /// The keychain does not say what it holds, or it holds a sign-in that
        /// the next start of the app deals with.
        case unreadable
    }

    /// Looked up at the tap, because the keychain may not have answered when
    /// the app started.
    static func newAccount(after found: StoredSignIn, in store: any TokenPairStore) -> NewAccount {
        switch found {
        case .live, .ranOut, .unreadable: return .unreadable
        case .nothing, .ended: break
        }
        let numbers = [store.hostLookup(.anonymousId), store.hostLookup(.keptAnonymousId)]
        for lookup in numbers {
            if case .failed = lookup { return .unreadable }
        }
        return numbers.contains { usable($0) != nil } ? .numberIsStored : .allowed
    }

    /// Only a whole number is worth offering.
    private static func usable(_ lookup: KeychainLookup) -> String? {
        let text = lookup.data.flatMap { String(data: $0, encoding: .utf8) }
        let digits = AnonNumberMask.storable(text)?.filter { $0.isASCII && $0.isNumber }
        return digits?.count == AnonNumberMask.length ? digits : nil
    }

    // MARK: What the app says

    static let note = "This device still keeps the number of your last account. If you sign in to another account, "
        + "that number is removed. Write it down first if you want to use it again."
    static let question = "Create a new account?"
    static let warning = "This device still keeps the number of your last account. A new account takes its place, "
        + "and the old number is then gone from this device. Write it down first if you want to use that account again."
    static let unreadable = "BirdoVPN could not read its data on this device, so no account was created. "
        + "Close the app and open it again."
}
