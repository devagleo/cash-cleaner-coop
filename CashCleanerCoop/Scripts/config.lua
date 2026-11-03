return {
    -- true: loading a save from the main menu starts a co-op session that others can join (false: solo). Steam
    -- invitations to join someone else's game are accepted either way.
    Host = true,
    -- Address the guest connects to with the join key or "coop join" without an argument.
    HostAddress = "127.0.0.1",
    -- Key that joins HostAddress from the main menu.
    JoinKey = "F8",
}
