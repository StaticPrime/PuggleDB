import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift Datashares folder")
struct RedshiftSharingExplorerTests {
    static let namespace = RedshiftSharingCatalogTests.namespace
    static let producer = "a1b2c3d4-5e6f-4a7b-8c9d-0e1f2a3b4c5d"

    static func session() -> ScriptedRelationalSession {
        RedshiftSharingCatalogTests.session { sql, _, database in
            #expect(database == "dev")
            switch sql {
            case RedshiftDatashares.listSQL:
                return Scripted.resultSet(["share_name", "share_owner", "source_database", "consumer_database", "share_type", "createdate", "is_publicaccessible",
                                           "share_acl", "producer_account", "producer_namespace", "managed_by"],
                                          [["sales", "100", "dev", nil, "OUTBOUND", "2026-03-01 10:00:00", "true", nil, "123456789012", Self.namespace, nil],
                                           ["sales", nil, nil, "sales_db", "INBOUND", nil, "false", nil, "210987654321", Self.producer, nil]])
                    + [RedshiftSharingCatalogTests.warning("Datashare pricing from namespace c3d4… couldn't be reached.")]
            case RedshiftDatashares.objectsSQL(share: "sales"):
                return Scripted.resultSet(["share_type", "share_name", "object_type", "object_name", "producer_account", "producer_namespace", "include_new"],
                                          [["OUTBOUND", "sales", "schema", "public", "123456789012", Self.namespace, "true"],
                                           ["OUTBOUND", "sales", "table", "public.orders", "123456789012", Self.namespace, nil],
                                           ["INBOUND", "sales", "table", "public.prices", "210987654321", Self.producer, nil]])
            default:
                return [.message(Scripted.error("Not scripted: \(sql)"))]
            }
        }
    }

    @Test("The folder lists outbound and inbound datashares with ids of their own, then the warnings Redshift sent: catches two datashares of one name taken for one, and a warning lost")
    func folder() async throws {
        let folder = RedshiftSharingExplorer.folder
        #expect(RedshiftSharingExplorer.handles(folder) && folder.isExpandable && folder.id == "datashares")
        let session = Self.session()
        let nodes = try await RedshiftSharingExplorer.children(of: folder, session: session)
        #expect(nodes.map(\.kind) == [RedshiftSharingExplorer.datashareKind, RedshiftSharingExplorer.datashareKind, RedshiftSharingExplorer.warningKind])
        #expect(Set(nodes.map(\.id)).count == 3 && nodes.allSatisfy { $0.id.hasPrefix("datashares/") })
        #expect(nodes[0].detail == "Outbound from dev" && nodes[0].badges.map(\.text) == ["Public"] && nodes[0].symbol == "square.and.arrow.up")
        #expect(nodes[1].detail == "Inbound, in sales_db" && nodes[1].database == "sales_db")
        #expect(nodes[2].title == "Datashare pricing from namespace c3d4… couldn't be reached." && !nodes[2].isExpandable)
        #expect(session.sentSQL == [RedshiftDatashares.listSQL])
    }

    @Test("A datashare's node gives back the datashare it was made from, and lists only its own direction's objects: catches an inbound datashare's objects shown under the outbound one of the same name")
    func objects() async throws {
        let outbound = RedshiftDatashareInfo(name: "sales", direction: .outbound, ownerID: 100, sourceDatabase: "dev", created: "2026-03-01 10:00:00",
                                             isPubliclyAccessible: true, producerAccount: "123456789012", producerNamespace: Self.namespace)
        let node = RedshiftSharingExplorer.datashareNode(outbound, under: RedshiftSharingExplorer.folder)
        #expect(RedshiftSharingExplorer.share(of: node) == outbound)
        #expect(node.target == .other(kind: "datashare", database: nil, schema: nil, name: "sales", parent: nil))
        let children = try await RedshiftSharingExplorer.children(of: node, session: Self.session())
        #expect(children.map(\.title) == ["public", "public.orders"])
        #expect(children.map(\.detail) == ["Schema", "Table"] && children[0].badges.map(\.text) == ["Includes new objects"])
        let found = RedshiftSharingExplorer.object(of: children[1])
        #expect(found?.share == "sales" && found?.direction == .outbound && found?.object.object == .table(schema: "public", name: "orders"))
        #expect(RedshiftSharingExplorer.share(of: children[1]) == nil && RedshiftSharingExplorer.object(of: node) == nil)
    }
}
