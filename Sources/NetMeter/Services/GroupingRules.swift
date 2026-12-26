import Foundation

/// 用户自定义的域名分组规则。
struct GroupingRule: Equatable, Sendable {
    /// 已归一化为小写的域名后缀，不含 `*.` 前缀。
    let pattern: String
    let name: String
}

/// 解析与应用「域名 → 自定义分组」规则。
///
/// 规则写法（每行一条，`#` 开头为注释）：
/// ```
/// googlevideo.com => YouTube
/// *.github.com = GitHub
/// ```
/// 匹配采用后缀语义：`a.b.googlevideo.com` 命中 `googlevideo.com`；
/// 多条命中时取最长的模式，保证 `video.google.com` 不会被 `google.com` 抢走。
enum GroupingRules {

    static func parse(_ text: String) -> [GroupingRule] {
        text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }

                let parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }

                var pattern = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                var name = parts[1].trimmingCharacters(in: .whitespaces)
                if name.hasPrefix(">") {
                    name = String(name.dropFirst()).trimmingCharacters(in: .whitespaces)
                }

                if pattern.hasPrefix("*.") {
                    pattern.removeFirst(2)
                }
                pattern = pattern.trimmingCharacters(in: CharacterSet(charactersIn: "."))

                guard !pattern.isEmpty, !name.isEmpty else { return nil }
                return GroupingRule(pattern: pattern, name: name)
            }
    }

    static func group(for host: String, rules: [GroupingRule]) -> String? {
        let candidate = host.lowercased()
        var best: GroupingRule?

        for rule in rules {
            guard candidate == rule.pattern || candidate.hasSuffix("." + rule.pattern) else { continue }
            if let current = best, current.pattern.count >= rule.pattern.count { continue }
            best = rule
        }

        return best?.name
    }
}
