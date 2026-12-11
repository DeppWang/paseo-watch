import Foundation

public enum PaseoWireMessages {
    public typealias Object = [String: Value]

    public enum Value: Codable, Equatable, Sendable {
        case null
        case bool(Bool)
        case integer(Int64)
        case number(Double)
        case string(String)
        case array([Value])
        case object(Object)

        public init(from decoder: any Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() { self = .null }
            else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
            else if let integer = try? value.decode(Int64.self) { self = .integer(integer) }
            else if let number = try? value.decode(Double.self) { self = .number(number) }
            else if let string = try? value.decode(String.self) { self = .string(string) }
            else if let array = try? value.decode([Self].self) { self = .array(array) }
            else { self = .object(try value.decode(Object.self)) }
        }

        public func encode(to encoder: any Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .null: try value.encodeNil()
            case .bool(let bool): try value.encode(bool)
            case .integer(let integer): try value.encode(integer)
            case .number(let number): try value.encode(number)
            case .string(let string): try value.encode(string)
            case .array(let array): try value.encode(array)
            case .object(let object): try value.encode(object)
            }
        }

        public var object: Object? {
            if case .object(let value) = self { return value }
            return nil
        }

        public var string: String? {
            if case .string(let value) = self { return value }
            return nil
        }
    }

    public struct ServerInfo: Equatable, Sendable {
        public let serverID: String
        public let features: Object
    }

    public enum AgentUpdate: Equatable, Sendable {
        case upsert(Object, project: Object? = nil)
        case remove(agentID: String)
    }

    public enum ResponseType: String, Sendable {
        case fetchAgents = "fetch_agents_response"
        case fetchWorkspaces = "fetch_workspaces_response"
        case sendAgentMessage = "send_agent_message_response"
        case agentCreated = "agent_created"
        case agentCreateFailed = "agent_create_failed"
        case createAgent = "agent.create.response"
        case cancelAgent = "cancel_agent_response"
        case fetchTimeline = "fetch_agent_timeline_response"
        case setTimelineSubscription = "agent.timeline.set_subscription.response"
        case rpcError = "rpc_error"
    }

    public enum Incoming: Equatable, Sendable {
        case helloRejected(reason: String, message: String?)
        case ping
        case pong
        case serverInfo(ServerInfo)
        case response(ResponseType, payload: Object)
        case agentUpdate(AgentUpdate)
        case agentStream(Object)
        case agentPermissionRequest(Object)
        case agentPermissionResolved(Object)
        case unknown(type: String)
    }

    public enum PermissionBehavior: String, Sendable {
        case allow, deny
    }

    public enum Request: Sendable {
        case fetchAgents(requestID: String)
        case fetchActiveAgents(requestID: String, subscribe: Bool = true)
        case fetchWorkspaces(requestID: String, limit: Int? = nil)
        case sendAgentMessage(requestID: String, agentID: String, text: String, messageID: String)
        case createAgent(requestID: String, workspaceID: String, initialPrompt: String, config: Object)
        case cancelAgent(requestID: String, agentID: String)
        case fetchTimeline(requestID: String, agentID: String, limit: Int, wholeTurns: Bool = false)
        case setTimelineSubscription(requestID: String, agentIDs: [String])
        case agentPermissionResponse(
            agentID: String, requestID: String, behavior: PermissionBehavior, selectedActionID: String? = nil
        )
    }

    public enum WireError: Error, Equatable {
        case malformedMessage, invalidTimelineLimit, invalidWorkspaceLimit, emptyClientID
    }

    public static func encodeHello(clientID: String, password: String? = nil) throws -> String {
        guard !clientID.isEmpty else { throw WireError.emptyClientID }
        var hello: Object = [
            "type": .string("hello"), "clientId": .string(clientID), "clientType": .string("mobile"),
            "protocolVersion": .integer(1),
            "capabilities": .object([
                "hello_rejection": .bool(true), "evolvable_hello_rejection": .bool(true),
                "selective_agent_timeline": .bool(true), "all_providers": .bool(true),
            ]),
        ]
        if let password {
            hello["auth"] = .object(["kind": .string("password"), "password": .string(password)])
        }
        return try encode(hello)
    }

    public static func encode(_ request: Request) throws -> String {
        let type: String
        let requestID: String
        var fields: Object = [:]
        switch request {
        case .fetchAgents(let id):
            (type, requestID) = ("fetch_agents_request", id)
        case .fetchActiveAgents(let id, let subscribe):
            (type, requestID) = ("fetch_agents_request", id)
            fields = ["scope": .string("active"), "order": .string("updated_at"),
                      "page": .object(["limit": .integer(100)])]
            if subscribe { fields["subscribe"] = .object([:]) }
        case .fetchWorkspaces(let id, let limit):
            (type, requestID) = ("fetch_workspaces_request", id)
            if let limit {
                guard (1...200).contains(limit) else { throw WireError.invalidWorkspaceLimit }
                fields["page"] = .object(["limit": .integer(Int64(limit))])
            }
        case .sendAgentMessage(let id, let agentID, let text, let messageID):
            (type, requestID) = ("send_agent_message_request", id)
            fields = ["agentId": .string(agentID), "text": .string(text), "messageId": .string(messageID)]
        case .createAgent(let id, let workspaceID, let initialPrompt, let config):
            (type, requestID) = ("create_agent_request", id)
            fields = ["workspaceId": .string(workspaceID), "initialPrompt": .string(initialPrompt),
                      "config": .object(config)]
        case .cancelAgent(let id, let agentID):
            (type, requestID) = ("cancel_agent_request", id)
            fields = ["agentId": .string(agentID)]
        case .fetchTimeline(let id, let agentID, let limit, let wholeTurns):
            guard limit >= 0 else { throw WireError.invalidTimelineLimit }
            (type, requestID) = ("fetch_agent_timeline_request", id)
            fields = ["agentId": .string(agentID), "direction": .string("tail"),
                      "limit": .integer(Int64(limit)), "projection": .string("projected")]
            if wholeTurns { fields["wholeTurns"] = .bool(true) }
        case .setTimelineSubscription(let id, let agentIDs):
            (type, requestID) = ("agent.timeline.set_subscription.request", id)
            fields = ["agentIds": .array(agentIDs.map(Value.string))]
        case .agentPermissionResponse(let agentID, let id, let behavior, let actionID):
            (type, requestID) = ("agent_permission_response", id)
            var response = ["behavior": Value.string(behavior.rawValue)]
            if let actionID { response["selectedActionId"] = .string(actionID) }
            fields = ["agentId": .string(agentID), "response": .object(response)]
        }
        fields["type"] = .string(type)
        fields["requestId"] = .string(requestID)
        return try encode(["type": .string("session"), "message": .object(fields)])
    }

    public static func decode(_ text: String) throws -> Incoming {
        try JSONDecoder().decode(DecodedIncoming.self, from: Data(text.utf8)).value
    }

    private struct DecodedIncoming: Decodable {
        enum Key: String, CodingKey {
            case type, message, reason, payload
        }

        let value: Incoming

        init(from decoder: any Decoder) throws {
            let envelope = try decoder.container(keyedBy: Key.self)
            let type = try envelope.decode(String.self, forKey: .type)
            switch type {
            case "ping": value = .ping
            case "pong": value = .pong
            case "hello.rejected":
                value = .helloRejected(
                    reason: try envelope.decode(String.self, forKey: .reason),
                    message: try envelope.decodeIfPresent(String.self, forKey: .message)
                )
            case "session":
                value = try PaseoWireMessages.decodeSession(envelope.nestedContainer(
                    keyedBy: Key.self, forKey: .message
                ))
            default: value = .unknown(type: type)
            }
        }
    }

    private static func decodeSession(
        _ message: KeyedDecodingContainer<DecodedIncoming.Key>
    ) throws -> Incoming {
        let type = try message.decode(String.self, forKey: .type)
        let responseType = ResponseType(rawValue: type)
        switch type {
        case "pong": return .pong
        case "status", "agent_update", "agent_stream", "agent_permission_request", "agent_permission_resolved":
            break
        default:
            guard responseType != nil else { return .unknown(type: type) }
        }
        let payload = try message.decodeIfPresent(Object.self, forKey: .payload)
        switch (type, payload) {
        case ("status", let payload?) where payload["status"]?.string == "server_info":
            guard let id = payload["serverId"]?.string else { throw WireError.malformedMessage }
            return .serverInfo(ServerInfo(serverID: id, features: payload["features"]?.object ?? [:]))
        case ("status", let payload?) where payload["status"]?.string == "agent_created":
            return .response(.agentCreated, payload: payload)
        case ("status", let payload?) where payload["status"]?.string == "agent_create_failed":
            return .response(.agentCreateFailed, payload: payload)
        case ("agent_update", let payload?):
            switch payload["kind"]?.string {
            case "upsert":
                guard let agent = payload["agent"]?.object else { throw WireError.malformedMessage }
                return .agentUpdate(.upsert(agent, project: payload["project"]?.object))
            case "remove":
                guard let id = payload["agentId"]?.string else { throw WireError.malformedMessage }
                return .agentUpdate(.remove(agentID: id))
            default: return .unknown(type: type)
            }
        case ("agent_stream", let payload?): return .agentStream(payload)
        case ("agent_permission_request", let payload?): return .agentPermissionRequest(payload)
        case ("agent_permission_resolved", let payload?): return .agentPermissionResolved(payload)
        default:
            if let response = responseType {
                guard let payload else { throw WireError.malformedMessage }
                return .response(response, payload: payload)
            }
            return .unknown(type: type)
        }
    }

    static func encode(_ object: Object) throws -> String {
        String(decoding: try JSONEncoder().encode(object), as: UTF8.self)
    }
}
