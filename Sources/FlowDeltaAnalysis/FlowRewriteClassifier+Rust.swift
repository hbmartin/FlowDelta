import FlowDeltaCore
import Foundation

extension RewriteGrammar {
    /// Evidence for an immutable value with scalar Rust semantics. Computed values are admitted only for
    /// floating-point arithmetic, whose operators neither execute user code nor trap on overflow.
    func rustPrimitive(of source: SyntaxNode, binding: (SyntaxNode) -> String?) -> String? {
        let node = strippingParentheses(source)
        switch node.kind {
        case "identifier":
            return binding(node)
        case "boolean_literal":
            return "bool"
        case "char_literal":
            return "char"
        case "integer_literal":
            return Self.rustIntegerTypes.first(where: { node.text.hasSuffix($0) }) ?? "integer literal"
        case "float_literal":
            return Self.rustFloatTypes.first(where: { node.text.hasSuffix($0) }) ?? "float literal"
        default:
            guard let expression = binary(node), ["+", "-", "*", "/", "%"].contains(expression.op),
                  let left = rustPrimitive(of: expression.left, binding: binding), Self.rustFloatTypes.contains(left),
                  let right = rustPrimitive(of: expression.right, binding: binding),
                  right == left || right == "float literal"
            else { return nil }
            return left
        }
    }

    func rustParameterTypes(of entity: SourceEntity) -> [String: String] {
        guard language == .rust,
              let name = entity.qualifiedName.range(of: entity.name + "(", options: .backwards),
              let parameters = CallGraphBuilder
              .parameterClause(ofQualifiedName: String(entity.qualifiedName[name.lowerBound...]))
        else { return [:] }
        let names = Set((entity.parameterNames ?? []).map(nameKey))
        var result: [String: String] = [:]
        for parameter in parameters {
            guard let colon = parameter.firstIndex(of: ":") else { continue }
            let name = nameKey(String(parameter[..<colon]))
            let spelling = parameter[parameter.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
            let primitive = spelling.replacingOccurrences(of: "std::primitive::", with: "")
                .replacingOccurrences(of: "core::primitive::", with: "")
            guard names.contains(name), Self.rustPrimitiveTypes.contains(primitive) else { continue }
            result[name] = primitive
        }
        return result
    }

    private static let rustIntegerTypes = [
        "isize",
        "usize",
        "i128",
        "u128",
        "i64",
        "u64",
        "i32",
        "u32",
        "i16",
        "u16",
        "i8",
        "u8"
    ]
    private static let rustFloatTypes = ["f32", "f64"]
    private static let rustPrimitiveTypes = Set(rustIntegerTypes + rustFloatTypes + ["bool", "char"])
}
