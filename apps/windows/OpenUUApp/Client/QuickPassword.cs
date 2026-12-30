namespace OpenUU.Client;

/// <summary>The password in the quick connect box. It only ever belongs to the target next to it.</summary>
public sealed class QuickPassword
{
    private bool _typed;

    public string Value { get; private set; } = "";

    public void Type(string value)
    {
        if (value == Value) return;
        Value = value;
        _typed = value.Length > 0;
    }

    /// <summary>A password filled in from a saved device goes away with that device. One the user typed stays.</summary>
    public void TargetChanged(string? savedPassword)
    {
        if (!_typed) Value = savedPassword ?? "";
    }

    /// <summary>Starts over, so nothing typed for an earlier target is left behind.</summary>
    public void Reset(string? savedPassword = null)
    {
        _typed = false;
        Value = savedPassword ?? "";
    }
}
