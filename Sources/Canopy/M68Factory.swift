@_exported import CanopyM68

extension MachineFactory {
    /// Build an independent ARM1176 board using Canopy's M68 device models.
    public static func makeM68Machine(
        profile: M68Machine.Profile = .board, backend: m68_backend = m68_pinecone32
    ) throws -> M68Machine {
        try M68Machine(profile: profile, backend: backend)
    }
}
