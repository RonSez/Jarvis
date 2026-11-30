import Testing
@testable import JarvisCore

@Test func personaAddressesSir() {
    #expect(Persona.systemPrompt.contains("sir"))
    #expect(Persona.systemPrompt.contains("blank line"))
}
