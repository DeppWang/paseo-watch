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

    public enum PermissionBehavior: String, Sendable {
        case allow, deny
    }
}
