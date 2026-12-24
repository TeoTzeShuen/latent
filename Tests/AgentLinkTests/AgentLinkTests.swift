import AgentLink
import FilmSimCore
import Foundation
import Testing

@Suite struct AgentLinkTests {
    @Test func theSocketIsInTheCatalogsFolder() {
        #expect(AgentSocket.catalogDirectory().path == CatalogStore.defaultDirectory().path)
    }
}
