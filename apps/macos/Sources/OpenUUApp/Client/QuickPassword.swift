/// The password in the quick connect box. It only ever belongs to the target next to it.
struct QuickPassword {
    private(set) var value = ""
    private var typed = false

    mutating func type(_ newValue: String) {
        guard newValue != value else { return }
        value = newValue
        typed = !newValue.isEmpty
    }

    /// A password filled in from a saved device goes away with that device. One the user typed stays.
    mutating func targetChanged(savedPassword: String?) {
        if !typed { value = savedPassword ?? "" }
    }

    /// Starts over, so nothing typed for an earlier target is left behind.
    mutating func reset(savedPassword: String? = nil) {
        typed = false
        value = savedPassword ?? ""
    }
}
