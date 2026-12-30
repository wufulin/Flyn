import CoreGraphics
import DeviceCore
import Foundation
import Testing
import os

@Suite("模块分层边界与核心不变量守卫测试")
struct ArchitectureBoundaryAndInvariantGuardTests {

    // MARK: - 仓库路径解析与 Swift 源码词法剥离工具

    private static func repositoryRootURL(filePath: String = #filePath) throws -> URL {
        // #filePath -> <repo>/Packages/FlynKit/Tests/DeviceCoreTests/ArchitectureBoundaryAndInvariantGuardTests.swift
        let url = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent() // DeviceCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // FlynKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // <repo>
        let manifest = url.appendingPathComponent("Packages/FlynKit/Package.swift")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw NSError(
                domain: "ArchitectureBoundaryAndInvariantGuardTests",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "无法定位仓库根目录，缺失 \(manifest.path)"]
            )
        }
        return url
    }

    private static func swiftFiles(under directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var results: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension == "swift" {
                results.append(fileURL)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    private struct StringContext {
        let hashCount: Int
        let isTriple: Bool
        var interpolationParenDepth: Int
    }

    /// 剥离 Swift 源码中的单行注释、嵌套块注释与字面量字符串（保留换行符与字符串插值 `\(... )` 内的真实代码），
    /// 防止注释/文案造成误报，同时防止通过字符串插值或引号嵌套绕过守卫。
    static func stripSwiftCommentsAndStrings(_ source: String) -> String {
        let chars = Array(source)
        let count = chars.count
        var out: [Character] = []
        out.reserveCapacity(count)

        var i = 0
        var blockCommentDepth = 0
        var activeString: StringContext?
        var suspendedStrings: [StringContext] = []

        func matchesHashes(at start: Int, count hashCount: Int) -> Bool {
            guard start + hashCount <= count else { return false }
            for offset in 0..<hashCount {
                if chars[start + offset] != "#" { return false }
            }
            return true
        }

        func appendSpaces(_ n: Int) {
            for _ in 0..<n { out.append(" ") }
        }

        while i < count {
            // 1. 处于字符串字面量模式（尚未进入插值）
            if let str = activeString {
                if chars[i] == "\n" {
                    out.append("\n")
                    i += 1
                    if !str.isTriple {
                        activeString = nil
                    }
                    continue
                }

                // 检查字符串插值开始：\ + hashCount 个 '#' + '('
                if chars[i] == "\\" && matchesHashes(at: i + 1, count: str.hashCount) {
                    let parenIdx = i + 1 + str.hashCount
                    if parenIdx < count && chars[parenIdx] == "(" {
                        appendSpaces(1 + str.hashCount)
                        out.append("(")
                        var pushed = str
                        pushed.interpolationParenDepth = 1
                        suspendedStrings.append(pushed)
                        activeString = nil
                        i = parenIdx + 1
                        continue
                    }
                    // 普通转义（对原始字符串仅当后续匹配 hashCount 个 '#' 才生效）
                    if str.hashCount == 0 {
                        out.append(" ")
                        if i + 1 < count {
                            out.append(chars[i + 1] == "\n" ? "\n" : " ")
                            i += 2
                        } else {
                            i += 1
                        }
                        continue
                    } else if parenIdx < count {
                        appendSpaces(1 + str.hashCount)
                        out.append(chars[parenIdx] == "\n" ? "\n" : " ")
                        i = parenIdx + 1
                        continue
                    }
                }

                // 检查字符串结束引号 + hashCount 个 '#'
                let quoteLen = str.isTriple ? 3 : 1
                if chars[i] == "\"" {
                    let quotesOK = str.isTriple
                        ? (i + 2 < count && chars[i + 1] == "\"" && chars[i + 2] == "\"")
                        : true
                    if quotesOK && matchesHashes(at: i + quoteLen, count: str.hashCount) {
                        appendSpaces(quoteLen + str.hashCount)
                        i += quoteLen + str.hashCount
                        activeString = nil
                        continue
                    }
                }

                out.append(" ")
                i += 1
                continue
            }

            // 2. 处于嵌套块注释模式
            if blockCommentDepth > 0 {
                if chars[i] == "/" && i + 1 < count && chars[i + 1] == "*" {
                    blockCommentDepth += 1
                    appendSpaces(2)
                    i += 2
                } else if chars[i] == "*" && i + 1 < count && chars[i + 1] == "/" {
                    blockCommentDepth -= 1
                    appendSpaces(2)
                    i += 2
                } else if chars[i] == "\n" {
                    out.append("\n")
                    i += 1
                } else {
                    out.append(" ")
                    i += 1
                }
                continue
            }

            // 3. 代码模式：若正处于外层字符串插值内，跟踪圆括号平衡
            if !suspendedStrings.isEmpty {
                if chars[i] == "(" {
                    suspendedStrings[suspendedStrings.count - 1].interpolationParenDepth += 1
                    out.append("(")
                    i += 1
                    continue
                }
                if chars[i] == ")" {
                    suspendedStrings[suspendedStrings.count - 1].interpolationParenDepth -= 1
                    out.append(")")
                    i += 1
                    if suspendedStrings[suspendedStrings.count - 1].interpolationParenDepth == 0 {
                        activeString = suspendedStrings.removeLast()
                    }
                    continue
                }
            }

            // 单行注释
            if chars[i] == "/" && i + 1 < count && chars[i + 1] == "/" {
                while i < count && chars[i] != "\n" {
                    out.append(" ")
                    i += 1
                }
                continue
            }

            // 块注释开始
            if chars[i] == "/" && i + 1 < count && chars[i + 1] == "*" {
                blockCommentDepth = 1
                appendSpaces(2)
                i += 2
                continue
            }

            // 原始字符串 #"..."# 或 #"""..."""#
            if chars[i] == "#" {
                var hashCount = 0
                var j = i
                while j < count && chars[j] == "#" {
                    hashCount += 1
                    j += 1
                }
                if j < count && chars[j] == "\"" {
                    let isTriple = (j + 2 < count && chars[j + 1] == "\"" && chars[j + 2] == "\"")
                    let quoteLen = isTriple ? 3 : 1
                    appendSpaces(hashCount + quoteLen)
                    activeString = StringContext(hashCount: hashCount, isTriple: isTriple, interpolationParenDepth: 0)
                    i = j + quoteLen
                    continue
                }
            }

            // 普通字符串 "..." 或多行字符串 """..."""
            if chars[i] == "\"" {
                let isTriple = (i + 2 < count && chars[i + 1] == "\"" && chars[i + 2] == "\"")
                let quoteLen = isTriple ? 3 : 1
                appendSpaces(quoteLen)
                activeString = StringContext(hashCount: 0, isTriple: isTriple, interpolationParenDepth: 0)
                i += quoteLen
                continue
            }

            out.append(chars[i])
            i += 1
        }

        return String(out)
    }

    /// 跨行词法扫描提取所有顶级 `import` 模块名（兼容 `@attr(...)` 含空格/换行、`import\nModule`、访问修饰符、子模块声明及分号分隔）。
    static func extractImportedModules(from source: String) -> [String] {
        let stripped = stripSwiftCommentsAndStrings(source)
        let chars = Array(stripped)
        let count = chars.count
        let kindKeywords: Set<String> = [
            "typealias", "struct", "class", "enum", "protocol", "let", "var", "func", "actor"
        ]

        func isIdentStart(_ c: Character) -> Bool {
            c == "_" || c.isLetter
        }
        func isIdentContinue(_ c: Character) -> Bool {
            c == "_" || c.isLetter || c.isNumber
        }

        // 将剥离注释/字符串后的代码切为精简词元流（保留符号以准确识别 `@attr(...)` 与模块名）。
        var tokens: [String] = []
        var i = 0
        while i < count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            if ch == "`" {
                // 反引号转义标识符 `import` 或 `ModuleName`
                var j = i + 1
                while j < count && chars[j] != "`" && chars[j] != "\n" { j += 1 }
                if j < count && chars[j] == "`" {
                    tokens.append(String(chars[i...j]))
                    i = j + 1
                    continue
                }
            }
            if ch == "@" {
                var j = i + 1
                while j < count && isIdentContinue(chars[j]) { j += 1 }
                // 若属性带括号参数（可能跨行、含空格与嵌套括号），整体跳过为一个属性词元。
                var k = j
                while k < count && chars[k].isWhitespace { k += 1 }
                if k < count && chars[k] == "(" {
                    var depth = 0
                    while k < count {
                        if chars[k] == "(" { depth += 1 }
                        else if chars[k] == ")" {
                            depth -= 1
                            if depth == 0 {
                                k += 1
                                break
                            }
                        }
                        k += 1
                    }
                    tokens.append(String(chars[i..<k]))
                    i = k
                    continue
                }
                tokens.append(String(chars[i..<j]))
                i = j
                continue
            }
            if isIdentStart(ch) {
                var j = i + 1
                while j < count && isIdentContinue(chars[j]) { j += 1 }
                tokens.append(String(chars[i..<j]))
                i = j
                continue
            }
            tokens.append(String(ch))
            i += 1
        }

        var modules: [String] = []
        var idx = 0
        while idx < tokens.count {
            if tokens[idx] == "import" {
                // 排除成员访问 `foo.import` 或声明名 `func import`
                let prev = idx > 0 ? tokens[idx - 1] : nil
                if prev == "." || prev == "func" || prev == "var" || prev == "let" || prev == "case" {
                    idx += 1
                    continue
                }
                var next = idx + 1
                if next < tokens.count && kindKeywords.contains(tokens[next]) {
                    next += 1
                }
                if next < tokens.count {
                    let raw = tokens[next].trimmingCharacters(in: CharacterSet(charactersIn: "`"))
                    if !raw.isEmpty, let first = raw.first, isIdentStart(first) {
                        modules.append(raw)
                    }
                    idx = next + 1
                    continue
                }
            }
            idx += 1
        }
        return modules
    }

    // MARK: - Package.swift 平衡栈解析器

    enum ManifestParseError: Error, Equatable {
        case unresolvedDependenciesExpression(target: String)
        case malformedTargetBlock(String)
    }

    /// 剥离 Package.swift 注释但完整保留字符串字面量。
    private static func stripCommentsPreservingStrings(_ source: String) -> String {
        let chars = Array(source)
        let count = chars.count
        var out: [Character] = []
        out.reserveCapacity(count)
        var i = 0
        var inString = false
        var blockDepth = 0

        while i < count {
            if blockDepth > 0 {
                if chars[i] == "/" && i + 1 < count && chars[i + 1] == "*" {
                    blockDepth += 1
                    i += 2
                } else if chars[i] == "*" && i + 1 < count && chars[i + 1] == "/" {
                    blockDepth -= 1
                    i += 2
                } else {
                    if chars[i] == "\n" { out.append("\n") }
                    i += 1
                }
                continue
            }
            if inString {
                out.append(chars[i])
                if chars[i] == "\\" && i + 1 < count {
                    out.append(chars[i + 1])
                    i += 2
                    continue
                }
                if chars[i] == "\"" {
                    inString = false
                }
                i += 1
                continue
            }
            if chars[i] == "\"" {
                inString = true
                out.append(chars[i])
                i += 1
                continue
            }
            if chars[i] == "/" && i + 1 < count && chars[i + 1] == "/" {
                while i < count && chars[i] != "\n" { i += 1 }
                continue
            }
            if chars[i] == "/" && i + 1 < count && chars[i + 1] == "*" {
                blockDepth = 1
                i += 2
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    /// 定位配对的闭合符号索引（跳过字符串字面量内的所有括号）。
    private static func matchingCloseIndex(
        in chars: [Character],
        openIndex: Int,
        open: Character,
        close: Character
    ) -> Int? {
        var depth = 0
        var i = openIndex
        var inString = false
        while i < chars.count {
            let ch = chars[i]
            if inString {
                if ch == "\\" && i + 1 < chars.count {
                    i += 2
                    continue
                }
                if ch == "\"" { inString = false }
                i += 1
                continue
            }
            if ch == "\"" {
                inString = true
                i += 1
                continue
            }
            if ch == open {
                depth += 1
            } else if ch == close {
                depth -= 1
                if depth == 0 { return i }
            }
            i += 1
        }
        return nil
    }

    /// 按顶层逗号切分参数/数组元素（忽略嵌套括号与字符串内部逗号）。
    private static func splitTopLevelCommaElements(_ content: String) -> [String] {
        let chars = Array(content)
        var elements: [String] = []
        var current: [Character] = []
        var paren = 0
        var bracket = 0
        var brace = 0
        var inString = false
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inString {
                current.append(ch)
                if ch == "\\" && i + 1 < chars.count {
                    current.append(chars[i + 1])
                    i += 2
                    continue
                }
                if ch == "\"" { inString = false }
                i += 1
                continue
            }
            if ch == "\"" {
                inString = true
                current.append(ch)
                i += 1
                continue
            }
            switch ch {
            case "(": paren += 1; current.append(ch)
            case ")": paren -= 1; current.append(ch)
            case "[": bracket += 1; current.append(ch)
            case "]": bracket -= 1; current.append(ch)
            case "{": brace += 1; current.append(ch)
            case "}": brace -= 1; current.append(ch)
            case "," where paren == 0 && bracket == 0 && brace == 0:
                let item = String(current).trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty { elements.append(item) }
                current.removeAll(keepingCapacity: true)
            default:
                current.append(ch)
            }
            i += 1
        }
        let tail = String(current).trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { elements.append(tail) }
        return elements
    }

    /// 在 `Package.swift` 中查找指定方法调用（如 `.target` / `.testTarget` / `.executableTarget`），
    /// 正确处理括号前空白、字符串内括号、嵌套数组（如 `.when(platforms: [.macOS])`）及 `.product`/`.byName` 依赖。
    static func parsePackageTargets(in manifestSource: String, methodName: String) throws -> [String: [String]] {
        let cleaned = stripCommentsPreservingStrings(manifestSource)
        let chars = Array(cleaned)
        let needle = Array(".\(methodName)")
        var result: [String: [String]] = [:]

        var i = 0
        var inString = false
        while i < chars.count {
            if inString {
                if chars[i] == "\\" && i + 1 < chars.count { i += 2; continue }
                if chars[i] == "\"" { inString = false }
                i += 1
                continue
            }
            if chars[i] == "\"" {
                inString = true
                i += 1
                continue
            }

            // 匹配 `.methodName` 后接空白与 `(`
            if i + needle.count <= chars.count && Array(chars[i..<(i + needle.count)]) == needle {
                let afterMethod = i + needle.count
                // 确认不是更长标识符的前缀
                if afterMethod < chars.count && (chars[afterMethod].isLetter || chars[afterMethod].isNumber || chars[afterMethod] == "_") {
                    i += 1
                    continue
                }
                var parenIdx = afterMethod
                while parenIdx < chars.count && chars[parenIdx].isWhitespace { parenIdx += 1 }
                guard parenIdx < chars.count && chars[parenIdx] == "(" else {
                    i += 1
                    continue
                }
                guard let closeIdx = matchingCloseIndex(in: chars, openIndex: parenIdx, open: "(", close: ")") else {
                    throw ManifestParseError.malformedTargetBlock(methodName)
                }

                let inner = String(chars[(parenIdx + 1)..<closeIdx])
                let args = splitTopLevelCommaElements(inner)
                var targetName: String?
                var deps: [String] = []

                for arg in args {
                    if let nameMatch = firstRegexCapture(in: arg, pattern: #"^name\s*:\s*"([^"]+)"$"#) {
                        targetName = nameMatch
                    } else if let colonIdx = arg.firstIndex(of: ":"),
                              arg[..<colonIdx].trimmingCharacters(in: .whitespacesAndNewlines) == "dependencies" {
                        let rhs = String(arg[arg.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        let rhsChars = Array(rhs)
                        guard rhsChars.first == "[",
                              let arrEnd = matchingCloseIndex(in: rhsChars, openIndex: 0, open: "[", close: "]"),
                              arrEnd == rhsChars.count - 1 else {
                            throw ManifestParseError.unresolvedDependenciesExpression(target: targetName ?? "<unknown>")
                        }
                        let arrInner = String(rhsChars[1..<arrEnd])
                        for depExpr in splitTopLevelCommaElements(arrInner) {
                            if let direct = firstRegexCapture(in: depExpr, pattern: #"^"([^"]+)"$"#) {
                                deps.append(direct)
                            } else if let named = firstRegexCapture(
                                in: depExpr,
                                pattern: #"^\.(?:target|byName|product)\s*\([^)]*?\bname\s*:\s*"([^"]+)""#
                            ) {
                                deps.append(named)
                            } else {
                                throw ManifestParseError.unresolvedDependenciesExpression(target: targetName ?? depExpr)
                            }
                        }
                    }
                }

                if let targetName {
                    result[targetName] = deps
                }
                i = closeIdx + 1
                continue
            }
            i += 1
        }
        return result
    }

    private static func firstRegexCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    private static func hasWordMatch(in text: String, pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return false
        }
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let forbiddenAppProcessPatterns: [String] = [
        #"(?<!\.)\b(?:Process|NSTask|NSUserUnixTask)\b"#,
        #"(?<!\.)\b(?:posix_spawn|posix_spawnp|popen|system|fork|vfork|execv|execvp|execve)\s*\("#,
        #"\b(?:openApplication|launchApplication)\s*\("#
    ]

    // MARK: - 1. 模块分层与依赖方向守卫

    @Test("守卫解析器自检：覆盖插值代码、跨行 import、带空格属性、嵌套数组 Package 依赖与子进程绕过反例")
    func boundaryParserDetectsHiddenImportsAndIgnoresComments() throws {
        // 1. import 提取：忽略注释与纯字符串，但必须捕获跨行、分号、带空格属性及插值后代码。
        let importSample = #"""
        // import AppKit
        /* outer /* import SwiftUI */ import AppleBridge */
        let fake = "import AndroidBridge"
        let raw = #"import AppKit"#
        let tricky = "\(/* " */ "x")"; import AppKit
        @_spi(Private, Internal)
        import
            SwiftUI
        import /*
        */ Media.Submodule
        @preconcurrency public import struct DeviceCore.SessionKey
        """#
        let extracted = Self.extractImportedModules(from: importSample)
        #expect(extracted == ["AppKit", "SwiftUI", "Media", "DeviceCore"])

        // 2. 字符串插值必须保留插值内真实代码，同时剥离插值内字面量字符串避免误报。
        let interpolationWithViolation = #"let s = "\(await actor.val) \(Process.run(url, arguments: []))""#
        let strippedViolation = Self.stripSwiftCommentsAndStrings(interpolationWithViolation)
        #expect(Self.hasWordMatch(in: strippedViolation, pattern: #"\bawait\b"#))
        #expect(Self.forbiddenAppProcessPatterns.contains { Self.hasWordMatch(in: strippedViolation, pattern: $0) })

        let interpolationWithSafeLiteral = #"let s = "state: \(flag ? "await" : "Process")"; let f = Font.system(.body); let info = ProcessInfo.processInfo"#
        let strippedSafe = Self.stripSwiftCommentsAndStrings(interpolationWithSafeLiteral)
        #expect(!Self.hasWordMatch(in: strippedSafe, pattern: #"\bawait\b"#))
        #expect(!Self.forbiddenAppProcessPatterns.contains { Self.hasWordMatch(in: strippedSafe, pattern: $0) })

        // 3. 进程启动变体全部命中拦截（Process.run / launchedProcess / popen / openApplication）。
        for bypass in [
            "try Process.run(url, arguments: [])",
            "Process.launchedProcess(launchPath: path, arguments: [])",
            "let p = Process.init()",
            "let fp = popen(cmd, mode)",
            "NSWorkspace.shared.openApplication(at: url, configuration: cfg)"
        ] {
            let strippedBypass = Self.stripSwiftCommentsAndStrings(bypass)
            #expect(
                Self.forbiddenAppProcessPatterns.contains { Self.hasWordMatch(in: strippedBypass, pattern: $0) },
                "守卫应拦截进程启动变体：\(bypass)"
            )
        }

        // 4. Package.swift 嵌套方括号条件依赖反例不可截断违规依赖。
        let trickyManifest = """
        let package = Package(
            name: "FlynKit",
            targets: [
                .target (
                    name: "Media",
                    dependencies: [
                        .target(name: "DeviceCore", condition: .when(platforms: [.macOS])),
                        .product(name: "ForbiddenProd", package: "SomePkg"),
                        "AppleBridge"
                    ],
                    cSettings: [.define("FOO(1)")]
                )
            ]
        )
        """
        let parsed = try Self.parsePackageTargets(in: trickyManifest, methodName: "target")
        #expect(parsed["Media"] == ["DeviceCore", "ForbiddenProd", "AppleBridge"])
    }

    @Test("Package.swift 目标依赖方向严格遵守 DeviceCore -> Media -> AndroidBridge / AppleBridge 分层 DAG")
    func packageManifestEnforcesLayeredTargetDependencies() throws {
        let root = try Self.repositoryRootURL()
        let manifestURL = root.appendingPathComponent("Packages/FlynKit/Package.swift")
        let manifest = try String(contentsOf: manifestURL, encoding: .utf8)

        let targets = try Self.parsePackageTargets(in: manifest, methodName: "target")
        #expect(
            Set(targets.keys) == Set(["DeviceCore", "Media", "AndroidBridge", "AppleBridge"]),
            "新增或变更 FlynKit 目标时必须同步更新分层约束与本守卫测试，当前解析结果：\(targets)"
        )
        #expect(targets["DeviceCore"] == [])
        #expect(targets["Media"] == ["DeviceCore"])
        #expect(Set(targets["AndroidBridge"] ?? []) == Set(["DeviceCore", "Media"]))
        #expect(Set(targets["AppleBridge"] ?? []) == Set(["DeviceCore", "Media"]))

        let testTargets = try Self.parsePackageTargets(in: manifest, methodName: "testTarget")
        #expect(
            Set(testTargets.keys) == Set(["DeviceCoreTests", "MediaTests", "AndroidBridgeTests", "AppleBridgeTests"]),
            "新增或变更测试目标时必须同步更新分层守卫，当前解析结果：\(testTargets)"
        )
        #expect(Set(testTargets["DeviceCoreTests"] ?? []) == Set(["DeviceCore"]))
        #expect(Set(testTargets["MediaTests"] ?? []) == Set(["Media", "DeviceCore"]))
        #expect(Set(testTargets["AndroidBridgeTests"] ?? []) == Set(["AndroidBridge", "DeviceCore", "Media"]))
        #expect(Set(testTargets["AppleBridgeTests"] ?? []) == Set(["AppleBridge", "DeviceCore", "Media"]))

        // 确认未意外引入未登记的可执行目标或二进制目标。
        let executableTargets = try Self.parsePackageTargets(in: manifest, methodName: "executableTarget")
        let binaryTargets = try Self.parsePackageTargets(in: manifest, methodName: "binaryTarget")
        #expect(executableTargets.isEmpty, "Package.swift 不应存在未登记的 executableTarget：\(executableTargets)")
        #expect(binaryTargets.isEmpty, "Package.swift 不应存在未经确认的 binaryTarget：\(binaryTargets)")
    }

    @Test("源码级 import 边界与 App 进程隔离：底层零 UI/逆向依赖、双平台桥接互不依赖、App 不直接起子进程")
    func sourceImportsComplyWithModuleLayeringBoundaries() throws {
        let root = try Self.repositoryRootURL()

        struct LayerRule {
            let relativePath: String
            let allowedModules: Set<String>?
            let forbiddenModules: Set<String>
        }

        let rules: [LayerRule] = [
            LayerRule(
                relativePath: "Packages/FlynKit/Sources/DeviceCore",
                allowedModules: ["Foundation", "CoreGraphics", "os", "Darwin"],
                forbiddenModules: [
                    "Media", "AndroidBridge", "AppleBridge", "AppKit", "SwiftUI",
                    "Metal", "MetalKit", "VideoToolbox", "CoreMedia", "CoreVideo", "AVFoundation"
                ]
            ),
            LayerRule(
                relativePath: "Packages/FlynKit/Sources/Media",
                allowedModules: nil,
                forbiddenModules: ["AndroidBridge", "AppleBridge", "AppKit", "SwiftUI"]
            ),
            LayerRule(
                relativePath: "Packages/FlynKit/Sources/AndroidBridge",
                allowedModules: nil,
                forbiddenModules: ["AppleBridge", "AppKit", "SwiftUI"]
            ),
            LayerRule(
                relativePath: "Packages/FlynKit/Sources/AppleBridge",
                allowedModules: nil,
                forbiddenModules: ["AndroidBridge", "AppKit", "SwiftUI"]
            )
        ]

        for rule in rules {
            let dir = root.appendingPathComponent(rule.relativePath)
            let files = try Self.swiftFiles(under: dir)
            #expect(!files.isEmpty, "目录不应为空：\(rule.relativePath)")
            for file in files {
                let source = try String(contentsOf: file, encoding: .utf8)
                let imports = Self.extractImportedModules(from: source)
                for mod in imports {
                    #expect(
                        !rule.forbiddenModules.contains(mod),
                        "\(file.lastPathComponent) 违反分层约束，禁止导入 \(mod)"
                    )
                    if let allowed = rule.allowedModules {
                        #expect(
                            allowed.contains(mod),
                            "\(file.lastPathComponent) 导入了未在 DeviceCore 白名单内的模块：\(mod)"
                        )
                    }
                }
            }
        }

        // App/Flyn：顶层组合层允许导入 DeviceCore/Media/AndroidBridge/AppleBridge 及 macOS UI 框架，
        // 但禁止直接创建或拉起任何外部子进程，且当前离线演示阶段不允许绕过平台抽象引入非预期依赖。
        let appDir = root.appendingPathComponent("App/Flyn")
        let appFiles = try Self.swiftFiles(under: appDir)
        #expect(!appFiles.isEmpty, "App/Flyn 不应为空")
        for file in appFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            let stripped = Self.stripSwiftCommentsAndStrings(source)
            for pattern in Self.forbiddenAppProcessPatterns {
                #expect(
                    !Self.hasWordMatch(in: stripped, pattern: pattern),
                    "App/Flyn/\(file.lastPathComponent) 不得直接拉起外部进程（命中 \(pattern)）"
                )
            }
        }
    }

    @Test("ADR 0006 热路径并发边界：输入路由/临界区与视频解码/渲染热路径禁止出现 await、Swift async 或 Task 派生")
    func hotPathFilesContainZeroAwaitSuspension() throws {
        let root = try Self.repositoryRootURL()
        let hotPathRelativeFiles = [
            "Packages/FlynKit/Sources/DeviceCore/DevicePermitStateMachine.swift",
            "Packages/FlynKit/Sources/DeviceCore/InputCriticalSection.swift",
            "Packages/FlynKit/Sources/DeviceCore/InputRouter.swift",
            "Packages/FlynKit/Sources/Media/LatestFrameSlot.swift",
            "Packages/FlynKit/Sources/Media/VideoToolboxDecoder.swift",
            "Packages/FlynKit/Sources/Media/MetalVideoRenderer.swift"
        ]

        for relativePath in hotPathRelativeFiles {
            let url = root.appendingPathComponent(relativePath)
            let source = try String(contentsOf: url, encoding: .utf8)
            let stripped = Self.stripSwiftCommentsAndStrings(source)
            #expect(
                !Self.hasWordMatch(in: stripped, pattern: #"\bawait\b"#),
                "\(relativePath) 属于 ADR 0006 同步热路径，禁止出现 await"
            )
            // 允许 GCD 非阻塞派发 `.async`（含成员访问点号与 async 之间的空白），禁止 Swift 并发 async 声明。
            let withoutMemberAsync = stripped.replacingOccurrences(
                of: #"\.\s*async\b"#,
                with: ".gcd_dispatch",
                options: .regularExpression
            )
            #expect(
                !Self.hasWordMatch(in: withoutMemberAsync, pattern: #"\basync\b"#),
                "\(relativePath) 属于 ADR 0006 同步热路径，禁止出现非 GCD 的 async 挂起声明"
            )
            #expect(
                !Self.hasWordMatch(in: stripped, pattern: #"(?<!\.)\bTask\s*(?:\.\s*detached|\{)"#),
                "\(relativePath) 属于 ADR 0006 同步热路径，禁止派生非结构化 Swift Concurrency Task"
            )
        }
    }

    // MARK: - 2. 补齐已落地但此前缺少直测的核心安全不变量

    private func makeReadySession(
        clock: ManualClock = ManualClock(initialNanoseconds: 10_000_000_000),
        capabilities: Capabilities = .touchOnly(),
        bindingRequired: Bool = false
    ) async -> (DeviceSession, ReplayControlConnection, InputRouter, SurfaceViewport) {
        let record = DeviceRecord(
            platform: .iOS,
            verifiedIdentity: DeviceIdentityToken(verifiedIdentifier: "GUARD-\(UUID().uuidString)"),
            displayName: "守卫样机",
            transport: .replay
        )
        let connection = ReplayControlConnection(initiallyOpen: true, clock: clock)
        let session = DeviceSession(
            record: record,
            isViewOnly: false,
            bindingRequired: bindingRequired,
            authorizationPolicy: .authorizedUntilRevoked,
            initialCapabilities: capabilities,
            initialScreenLockState: .unlocked,
            clock: clock,
            initialConnection: connection
        )
        let key = await session.currentSessionKey()
        let epoch = await session.currentConnectionEpoch()
        _ = await session.acceptFrameMetadata(
            session: key,
            frameID: 1,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        if bindingRequired {
            _ = await session.setBindingProof(
                BindingProof(
                    connectionToken: "guard-conn-1",
                    verifiedAtNanoseconds: clock.nowNanoseconds(),
                    validForNanoseconds: 10_000_000_000
                ),
                expectedSession: key,
                expectedConnectionEpoch: epoch
            )
        }
        _ = await session.enableControl(
            capabilities: capabilities,
            expectedSession: key,
            expectedConnectionEpoch: epoch
        )

        let router = InputRouter(clock: clock)
        router.register(session: session)
        let viewport = SurfaceViewport(boundsSize: CGSize(width: 300, height: 650))
        return (session, connection, router, viewport)
    }

    @Test("单项能力独立判定：各能力正反向独立阻断与放行，tap 非其他能力总开关且截图不受影响")
    func perCapabilityGatingBlocksUnavailableActionsIndependently() async {
        let (session, connection, router, viewport) = await makeReadySession(capabilities: .touchOnly())

        // 1. 正向：tap 可用，keyboard / text 各自独立阻断。
        let tapResult = router.sendTap(to: session.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        #expect(tapResult.wasDispatched)
        #expect(connection.committedRecords.count == 1)

        let keyResult = router.sendAction(.keyDown(usage: 0x04), to: session.deviceID)
        if case .rejected(.capabilityUnavailable(let cap, _)) = keyResult {
            #expect(cap == .keyboard)
        } else {
            Issue.record("预期 keyboard 不可用被独立阻断，实际：\(keyResult)")
        }

        let textResult = router.sendAction(.commitText(RedactedTextPayload("测试文本")), to: session.deviceID)
        if case .rejected(.capabilityUnavailable(let cap, _)) = textResult {
            #expect(cap == .text)
        } else {
            Issue.record("预期 text 不可用被独立阻断，实际：\(textResult)")
        }
        #expect(connection.committedRecords.count == 1)

        // 2. 反向：禁用 tap 与 home，但开放 drag / hold / keyboard / text，验证非 tap 能力独立放行。
        let reverseCaps = Capabilities(
            video: .available,
            capture: .available,
            tap: .unavailable(reason: "单点关闭"),
            drag: .available,
            hold: .available,
            home: .unavailable(reason: "Home 按键未开放"),
            keyboard: .available,
            text: .available
        )
        let snapForUpdate = session.currentPermitSnapshot
        _ = await session.enableControl(
            capabilities: reverseCaps,
            expectedSession: snapForUpdate.session,
            expectedConnectionEpoch: snapForUpdate.connectionEpoch
        )

        let blockedTap = router.sendTap(to: session.deviceID, viewPoint: CGPoint(x: 150, y: 325), viewport: viewport)
        if case .rejected(.capabilityUnavailable(let cap, _)) = blockedTap {
            #expect(cap == .tap)
        } else {
            Issue.record("预期 tap 不可用被独立阻断，实际：\(blockedTap)")
        }

        let blockedHome = router.sendAction(.home, to: session.deviceID)
        if case .rejected(.capabilityUnavailable(let cap, _)) = blockedHome {
            #expect(cap == .home)
        } else {
            Issue.record("预期 home 不可用被独立阻断，实际：\(blockedHome)")
        }
        #expect(connection.committedRecords.count == 1)
        #expect(session.currentSnapshot.canCaptureScreenshot == true)

        let (gestureID, dragBegin) = router.beginGesture(
            on: session.deviceID,
            viewPoint: CGPoint(x: 100, y: 200),
            viewport: viewport
        )
        #expect(dragBegin.wasDispatched)
        if let gestureID {
            let dragEnd = router.endGesture(
                gestureID: gestureID,
                viewPoint: CGPoint(x: 160, y: 300),
                viewport: viewport
            )
            #expect(dragEnd.wasDispatched)
        }
        #expect(router.sendAction(.hold(NormalizedPoint(u: 0.5, v: 0.5), durationMilliseconds: 500), to: session.deviceID).wasDispatched)
        #expect(router.sendAction(.keyDown(usage: 0x04), to: session.deviceID).wasDispatched)
        #expect(router.sendAction(.commitText(RedactedTextPayload("已开放文本")), to: session.deviceID).wasDispatched)
        #expect(connection.committedRecords.count == 6)
    }

    @Test("视频与控制状态解耦：视频丢失暂停输入并中断在途手势；控制断线仍可续帧与截图但阻断输入")
    func videoInterruptionPausesInputWhileControlFaultPreservesVideoAndCapture() async {
        // 1. 视频丢失而控制仍就绪 -> 立即阻断新输入并清空进行中手势。
        let (videoLossSession, videoLossConnection, videoLossRouter, viewport) = await makeReadySession()
        let (activeGesture, beginRes) = videoLossRouter.beginGesture(
            on: videoLossSession.deviceID,
            viewPoint: CGPoint(x: 150, y: 250),
            viewport: viewport
        )
        #expect(beginRes.wasDispatched)
        #expect(videoLossConnection.committedRecords.count == 1)

        await videoLossSession.handleVideoInterrupted(reason: "视频流中断")

        let snapAfterVideoLoss = videoLossSession.currentSnapshot
        #expect(snapAfterVideoLoss.videoState.isReady == false)
        // 单一权威内核（fail-closed）：视频中断暂停控制、放弃未可信手势并关闭受污染连接，撤销旧授权。
        #expect(snapAfterVideoLoss.controlState.isReady == false)
        #expect(snapAfterVideoLoss.isInputAuthorized == false)
        #expect(snapAfterVideoLoss.activeConnectionID == nil)
        #expect(videoLossSession.inputExecutor.hasActiveGesture == false)

        if let activeGesture {
            let lateMove = videoLossRouter.updateGesture(
                gestureID: activeGesture,
                viewPoint: CGPoint(x: 160, y: 280),
                viewport: viewport
            )
            let lateUp = videoLossRouter.endGesture(
                gestureID: activeGesture,
                viewPoint: CGPoint(x: 170, y: 300),
                viewport: viewport
            )
            #expect(!lateMove.wasDispatched)
            #expect(!lateUp.wasDispatched)
        }

        let tapDuringVideoLoss = videoLossRouter.sendTap(
            to: videoLossSession.deviceID,
            viewPoint: CGPoint(x: 150, y: 325),
            viewport: viewport
        )
        let homeDuringVideoLoss = videoLossRouter.sendAction(.home, to: videoLossSession.deviceID)
        #expect(!tapDuringVideoLoss.wasDispatched)
        #expect(!homeDuringVideoLoss.wasDispatched)
        #expect(videoLossConnection.committedRecords.count == 1)

        // 2. 控制通道故障而视频仍就绪 -> 画面可持续进帧且本地截图保留可用，输入全部被阻断（且撤权持久生效）。
        let (controlFaultSession, controlFaultConnection, controlFaultRouter, _) = await makeReadySession()
        let key = await controlFaultSession.currentSessionKey()
        await controlFaultSession.disableControl(
            reason: "控制通道断开",
            controlState: .fault(reason: "控制通道断开", recoverable: true)
        )

        let nextFrame = await controlFaultSession.acceptFrameMetadata(
            session: key,
            frameID: 2,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        #expect(nextFrame?.frameID == 2)

        let snapAfterControlFault = controlFaultSession.currentSnapshot
        #expect(snapAfterControlFault.videoState.isReady == true)
        #expect(snapAfterControlFault.canCaptureScreenshot == true)
        #expect(snapAfterControlFault.controlState.isReady == false)
        #expect(snapAfterControlFault.isInputAuthorized == false)

        let tapDuringControlFault = controlFaultRouter.sendTap(
            to: controlFaultSession.deviceID,
            viewPoint: CGPoint(x: 150, y: 325),
            viewport: viewport
        )
        let homeDuringControlFault = controlFaultRouter.sendAction(.home, to: controlFaultSession.deviceID)
        if case .rejected(let reason) = tapDuringControlFault {
            let blockedAsExpected: Bool
            switch reason {
            case .controlNotReady, .unauthorizedOrRevoked: blockedAsExpected = true
            default: blockedAsExpected = false
            }
            #expect(blockedAsExpected, "预期控制断线阻断 tap，实际：\(reason)")
        } else {
            Issue.record("预期控制断线阻断 tap，实际：\(tapDuringControlFault)")
        }
        if case .rejected(let reason) = homeDuringControlFault {
            let blockedAsExpected: Bool
            switch reason {
            case .controlNotReady, .unauthorizedOrRevoked: blockedAsExpected = true
            default: blockedAsExpected = false
            }
            #expect(blockedAsExpected, "预期控制断线阻断 home，实际：\(reason)")
        } else {
            Issue.record("预期控制断线阻断 home，实际：\(homeDuringControlFault)")
        }
        #expect(controlFaultConnection.committedRecords.isEmpty)
    }

    @Test("重连后须核对新代次画面与同机绑定才恢复输入，旧代次帧无效且绝不补发断线前排队操作")
    func reconnectRequiresFreshFrameAndDoesNotReplayQueuedOperations() async {
        let clock = ManualClock(initialNanoseconds: 20_000_000_000)
        let (session, connection, router, viewport) = await makeReadySession(clock: clock, bindingRequired: true)
        let oldContext = session.currentPermitSnapshot.currentInputContext(owner: .localUser)
        let oldKey = oldContext.session

        // 在异步输入队列中滞留两条操作，在断线瞬间验证在途旧代次被拒、排队项被清空且绝不补发。
        let enteredContinuationLock = OSAllocatedUnfairLock<(entered: Bool, continuation: CheckedContinuation<Void, Never>?)>(
            initialState: (false, nil)
        )
        let hookReleaseSignaled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let releaseHook = DispatchSemaphore(value: 0)
        let releaseOnceLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let signalReleaseOnce: @Sendable () -> Void = {
            let shouldSignal = releaseOnceLock.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldSignal {
                releaseHook.signal()
            }
        }
        defer { signalReleaseOnce() }
        session.inputExecutor.setBeforeCriticalSectionCheckHook { intent in
            if intent.sequence == 1 {
                let cont: CheckedContinuation<Void, Never>? = enteredContinuationLock.withLock { state in
                    state.entered = true
                    let c = state.continuation
                    state.continuation = nil
                    return c
                }
                cont?.resume()
                let waitResult = releaseHook.wait(timeout: .now() + 30)
                hookReleaseSignaled.withLock { $0 = (waitResult == .success) }
            }
        }

        let resultsLock = OSAllocatedUnfairLock<[UInt64: InputDispatchResult]>(initialState: [:])
        session.inputExecutor.enqueue(
            InputIntent(
                context: oldContext,
                sequence: 1,
                action: .tap(NormalizedPoint(u: 0.4, v: 0.4)),
                enqueuedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { result in
            resultsLock.withLock { $0[1] = result }
        }
        await withCheckedContinuation { continuation in
            let alreadyEntered: Bool = enteredContinuationLock.withLock { state in
                if state.entered { return true }
                state.continuation = continuation
                return false
            }
            if alreadyEntered {
                continuation.resume()
            }
        }

        session.inputExecutor.enqueue(
            InputIntent(
                context: oldContext,
                sequence: 2,
                action: .tap(NormalizedPoint(u: 0.6, v: 0.6)),
                enqueuedAtNanoseconds: clock.nowNanoseconds()
            )
        ) { result in
            resultsLock.withLock { $0[2] = result }
        }

        // 触发断线重连：代次递增、清空旧绑定与排队操作。
        _ = await session.invalidateSessionAndBeginReconnect(reason: "无线重连", recoverable: true)
        signalReleaseOnce()
        session.inputExecutor.flush()
        session.inputExecutor.setBeforeCriticalSectionCheckHook(nil)
        #expect(hookReleaseSignaled.withLock { $0 } == true)

        let newKey = await session.currentSessionKey()
        #expect(newKey.generation == oldKey.generation + 1)

        let queuedResults = resultsLock.withLock { $0 }
        #expect(queuedResults[2] == .rejected(.queueDrained))
        // Item 1 已在 Phase 1 签发一次性令牌，断线重连已主动销毁待消费令牌（INV-4），唤醒进入消费必按令牌作废拒绝且 0 写入。
        if case .rejected(.permitTokenRevokedOrUnknown) = queuedResults[1] {} else {
            Issue.record("预期断线重连销毁在途一次性令牌，实际：\(String(describing: queuedResults[1]))")
        }
        #expect(connection.committedRecords.isEmpty)

        // 旧代次帧到达必须被拒收，且不能解除「等待新画面」门禁。
        let staleFrameAfterReconnect = await session.acceptFrameMetadata(
            session: oldKey,
            frameID: 99,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        #expect(staleFrameAfterReconnect == nil)

        // 传输恢复但尚未收到新代次画面：必须保持 awaitingBinding 且阻断输入，不补发旧队列。
        let epochAfterReconnect = await session.currentConnectionEpoch()
        _ = await session.markRecovered(
            controlReady: true,
            capabilities: .touchOnly(),
            expectedSession: newKey,
            expectedConnectionEpoch: epochAfterReconnect
        )
        if case .awaitingBinding = session.currentSnapshot.controlState {} else {
            Issue.record("预期未核对新画面前保持 awaitingBinding，实际：\(session.currentSnapshot.controlState)")
        }
        let blockedBeforeFreshFrame = router.sendTap(
            to: session.deviceID,
            viewPoint: CGPoint(x: 150, y: 325),
            viewport: viewport
        )
        #expect(!blockedBeforeFreshFrame.wasDispatched)
        #expect(connection.committedRecords.isEmpty)

        // 收到新代次新帧但尚未重新核对同机绑定：仍须保持 awaitingBinding 且拒绝输入。
        _ = await session.acceptFrameMetadata(
            session: newKey,
            frameID: 2,
            sourceSize: PixelSize(width: 1080, height: 2340),
            orientation: .portrait0
        )
        _ = await session.markRecovered(
            controlReady: true,
            capabilities: .touchOnly(),
            expectedSession: newKey,
            expectedConnectionEpoch: epochAfterReconnect
        )
        if case .awaitingBinding = session.currentSnapshot.controlState {} else {
            Issue.record("预期未重新写入同机证明前保持 awaitingBinding，实际：\(session.currentSnapshot.controlState)")
        }
        let blockedBeforeBinding = router.sendTap(
            to: session.deviceID,
            viewPoint: CGPoint(x: 150, y: 325),
            viewport: viewport
        )
        #expect(!blockedBeforeBinding.wasDispatched)
        #expect(connection.committedRecords.isEmpty)

        // 重新核对同机绑定、确认控制就绪并显式重新授权后，仅响应新操作（断线前排队操作仍为 0 补发）。
        _ = await session.markRecovered(
            bindingProof: BindingProof(
                connectionToken: "guard-conn-2",
                verifiedAtNanoseconds: clock.nowNanoseconds(),
                validForNanoseconds: 10_000_000_000
            ),
            controlReady: true,
            capabilities: .touchOnly(),
            expectedSession: newKey,
            expectedConnectionEpoch: epochAfterReconnect
        )
        #expect(session.currentSnapshot.controlState == .ready)
        let grantSnap = session.currentPermitSnapshot
        let grantedSeq = await session.grantInputAuthorization(
            owner: .localUser,
            expectedSession: newKey,
            expectedConnectionEpoch: grantSnap.connectionEpoch,
            expectedAuthorizationSequence: grantSnap.authorizationSequence
        )
        #expect(grantedSeq != nil)

        let freshTap = router.sendTap(
            to: session.deviceID,
            viewPoint: CGPoint(x: 150, y: 325),
            viewport: viewport
        )
        #expect(freshTap.wasDispatched)
        #expect(connection.committedRecords.count == 1)
        #expect(connection.committedRecords[0].payload.session == newKey)
    }

    @Test("生产代码防崩溃守卫：Packages/FlynKit/Sources 与 App/Flyn 禁止 try! 及非 init(coder:) 的 fatalError")
    func productionSourcesBanForceTryAndUnexpectedFatalError() throws {
        let root = try Self.repositoryRootURL()
        let guardedDirs = [
            root.appendingPathComponent("Packages/FlynKit/Sources"),
            root.appendingPathComponent("App/Flyn")
        ]
        var files: [URL] = []
        for dir in guardedDirs {
            let found = try Self.swiftFiles(under: dir)
            #expect(!found.isEmpty, "受保护目录不应为空：\(dir.path)")
            files.append(contentsOf: found)
        }

        let forceTryRegex = try NSRegularExpression(pattern: #"\btry!"#)
        let fatalErrorRegex = try NSRegularExpression(pattern: #"\bfatalError\s*\("#)
        let initCoderRegex = try NSRegularExpression(pattern: #"\binit\??\s*\(\s*coder\s*:"#)

        // 自检：注释伪造 `// init(coder:)` 加带空格 `fatalError ("...")` 绝不可绕过剥离后的上下文校验
        let adversarialStripped = Self.stripSwiftCommentsAndStrings("// init(coder:)\nfunc bad() {\n    fatalError (\"boom\")\n}")
        let adversarialLines = adversarialStripped.components(separatedBy: "\n")
        #expect(!adversarialLines.joined(separator: " ").contains("init(coder:"))
        #expect(fatalErrorRegex.firstMatch(in: adversarialLines[2], range: NSRange(location: 0, length: (adversarialLines[2] as NSString).length)) != nil)

        var violations: [String] = []
        for file in files {
            let rel = file.path.replacingOccurrences(of: root.path + "/", with: "")
            let raw = try String(contentsOf: file, encoding: .utf8)
            let stripped = Self.stripSwiftCommentsAndStrings(raw)
            let strippedLines = stripped.components(separatedBy: "\n")
            for (idx, line) in strippedLines.enumerated() {
                let nsLine = line as NSString
                let lineRange = NSRange(location: 0, length: nsLine.length)
                if forceTryRegex.firstMatch(in: line, range: lineRange) != nil {
                    violations.append("\(rel):\(idx + 1) 禁止在生产代码使用 try!")
                }
                if fatalErrorRegex.firstMatch(in: line, range: lineRange) != nil {
                    let prevContext = (max(0, idx - 3)...idx).map { strippedLines[$0] }.joined(separator: " ")
                    let nsContext = prevContext as NSString
                    if initCoderRegex.firstMatch(in: prevContext, range: NSRange(location: 0, length: nsContext.length)) == nil {
                        violations.append("\(rel):\(idx + 1) 禁止在 init(coder:) 之外使用 fatalError")
                    }
                }
            }
        }
        #expect(violations.isEmpty, "生产代码崩溃守卫违规：\n\(violations.joined(separator: "\n"))")
    }

    @Test("主线程与核心域防阻塞守卫：App/Flyn 视图层与 DeviceCore 禁止同步休眠及主线程阻塞调用")
    func uiAndDeviceCoreBanBlockingMainThreadAndSleepCalls() throws {
        let root = try Self.repositoryRootURL()
        let appBlockingPatterns: [(pattern: String, label: String)] = [
            (#"\bThread\s*\.\s*sleep\b"#, "Thread.sleep"),
            (#"(?<!\.)\b(?:usleep|sleep|nanosleep)\s*\("#, "POSIX sleep/usleep/nanosleep"),
            (#"\bDispatchQueue\s*\.\s*main\s*\.\s*sync\b"#, "DispatchQueue.main.sync"),
            (#"(?<!\.)\bDispatchSemaphore\b"#, "DispatchSemaphore"),
            (#"\bwaitUntilExit\s*\("#, "waitUntilExit()"),
            (#"\bRunLoop\s*\.\s*(?:current|main)\s*\.\s*run\s*\("#, "RunLoop.run()")
        ]
        let coreBlockingPatterns: [(pattern: String, label: String)] = [
            (#"\bThread\s*\.\s*sleep\b"#, "Thread.sleep"),
            (#"(?<!\.)\b(?:usleep|sleep|nanosleep)\s*\("#, "POSIX sleep/usleep/nanosleep"),
            (#"\bDispatchQueue\s*\.\s*main\b"#, "DispatchQueue.main"),
            (#"\bRunLoop\s*\.\s*(?:current|main)\s*\.\s*run\s*\("#, "RunLoop.run()")
        ]

        // 自检：注释与纯字符串字面量不误报，字符串插值与空白拆分变体必须命中。
        let safeSample = Self.stripSwiftCommentsAndStrings("""
        // Thread.sleep(forTimeInterval: 1)
        let msg = "DispatchQueue.main.sync / DispatchSemaphore"
        """)
        #expect(!appBlockingPatterns.contains { Self.hasWordMatch(in: safeSample, pattern: $0.pattern) })

        for bypass in [
            #"let s = "\(Thread.sleep(forTimeInterval: 0.1))""#,
            "DispatchQueue . main . sync { }",
            "let sem = DispatchSemaphore(value: 0)",
            "proc.waitUntilExit()"
        ] {
            let strippedBypass = Self.stripSwiftCommentsAndStrings(bypass)
            #expect(
                appBlockingPatterns.contains { Self.hasWordMatch(in: strippedBypass, pattern: $0.pattern) },
                "防阻塞守卫应拦截：\(bypass)"
            )
        }

        let scanPlan: [(relativeDir: String, rules: [(pattern: String, label: String)])] = [
            ("App/Flyn", appBlockingPatterns),
            ("Packages/FlynKit/Sources/DeviceCore", coreBlockingPatterns)
        ]

        var violations: [String] = []
        for entry in scanPlan {
            let dir = root.appendingPathComponent(entry.relativeDir)
            let files = try Self.swiftFiles(under: dir)
            #expect(!files.isEmpty, "目录不应为空：\(entry.relativeDir)")
            for file in files {
                let rel = file.path.replacingOccurrences(of: root.path + "/", with: "")
                let raw = try String(contentsOf: file, encoding: .utf8)
                let strippedLines = Self.stripSwiftCommentsAndStrings(raw).components(separatedBy: "\n")
                for (idx, line) in strippedLines.enumerated() {
                    for rule in entry.rules where Self.hasWordMatch(in: line, pattern: rule.pattern) {
                        violations.append("\(rel):\(idx + 1) 禁止使用阻塞调用 \(rule.label)")
                    }
                }
            }
        }
        #expect(violations.isEmpty, "主线程与核心域防阻塞守卫违规：\n\(violations.joined(separator: "\n"))")
    }

    private static func lineNumber(atUTF16Offset offset: Int, in text: String) -> Int {
        let ns = text as NSString
        let clamped = max(0, min(offset, ns.length))
        let prefix = ns.substring(to: clamped)
        return prefix.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
    }

    private static func allMatches(in text: String, pattern: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
    }

    /// 提取剥离注释与字符串后的文本中，指定起始 `{` 对应的配对 `{ ... }` 主体区间（不含最外层花括号）。
    private static func extractBalancedBraceBody(in text: String, openingBraceUTF16Offset: Int) -> String? {
        let ns = text as NSString
        guard openingBraceUTF16Offset >= 0, openingBraceUTF16Offset < ns.length,
              ns.character(at: openingBraceUTF16Offset) == 0x7B else { return nil }
        var depth = 0
        var i = openingBraceUTF16Offset
        while i < ns.length {
            let ch = ns.character(at: i)
            if ch == 0x7B { // '{'
                depth += 1
            } else if ch == 0x7D { // '}'
                depth -= 1
                if depth == 0 {
                    let bodyStart = openingBraceUTF16Offset + 1
                    return ns.substring(with: NSRange(location: bodyStart, length: i - bodyStart))
                }
            }
            i += 1
        }
        return nil
    }

    /// 将一个类型或 extension 主体中嵌套的花括号 `{ ... }` 折叠为空 `{}`，便于精确扫描顶层成员声明头。
    private static func stripNestedBraceBodies(_ body: String) -> String {
        var result = ""
        result.reserveCapacity(body.count)
        var depth = 0
        for ch in body {
            if ch == "{" {
                if depth == 0 { result.append("{") }
                depth += 1
            } else if ch == "}" {
                depth = max(0, depth - 1)
                if depth == 0 { result.append("}") }
            } else if depth == 0 {
                result.append(ch)
            } else if ch == "\n" {
                result.append("\n")
            }
        }
        return result
    }

    /// 扫描单份剥离后 Swift 源码是否公开暴露了可写 `ControlConnection` / `inputTransport` / `controlConnection`（覆盖跨行声明与 `public extension`）。
    private static func scanBridgeWritableConnectionExposures(in stripped: String, relativePath: String) -> [String] {
        var violations: [String] = []
        let directRules: [(pattern: String, label: String)] = [
            (
                #"\b(?:public|open)\b(?:\s+(?:final|indirect|nonisolated|@\w+(?:\([^)]*\))?))*\s+(?:class|struct|actor|enum|typealias)\s+(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b"#,
                "公开声明 ControlConnection 类型"
            ),
            (
                #"\b(?:public|open)\b(?:\s+(?:nonisolated|static|class|weak|unowned|lazy|@\w+(?:\([^)]*\))?))*\s+(?:var|let)\s+(?:(?:inputTransport|controlConnection)\b|[^=;{]*\b(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b)"#,
                "公开暴露 ControlConnection / inputTransport / controlConnection 属性"
            ),
            (
                #"\b(?:public|open)\b(?:\s+(?:nonisolated|static|class|override|final|mutating|@\w+(?:\([^)]*\))?))*\s+(?:func\s+(?:inputTransport|controlConnection)\b|(?:func|subscript)\b[^{;]*->\s*[^{;]*\b(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b)"#,
                "公开方法/下标返回 ControlConnection 或命名为 inputTransport / controlConnection"
            )
        ]

        for rule in directRules {
            for match in Self.allMatches(in: stripped, pattern: rule.pattern) {
                let line = Self.lineNumber(atUTF16Offset: match.range.location, in: stripped)
                violations.append("\(relativePath):\(line) \(rule.label)")
            }
        }

        // 扫描 `public extension` / `open extension` 中所有未显式声明 internal/fileprivate/private 的隐式公开成员。
        let extHeaderMatches = Self.allMatches(in: stripped, pattern: #"\b(?:public|open)\s+extension\b[^{]*\{"#)
        let extMemberRules: [(pattern: String, label: String)] = [
            (
                #"(?<!\binternal\s)(?<!\bprivate\s)(?<!\bfileprivate\s)\b(?:class|struct|actor|enum|typealias)\s+(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b"#,
                "public extension 公开声明 ControlConnection 类型"
            ),
            (
                #"\b(?:var|let)\s+(?:(?:inputTransport|controlConnection)\b|[^=;{]*\b(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b)"#,
                "public extension 隐式公开暴露 ControlConnection / inputTransport / controlConnection 属性"
            ),
            (
                #"\bfunc\s+(?:inputTransport|controlConnection)\b|\b(?:func|subscript)\b[^{;]*->\s*[^{;]*\b(?:ScrcpyControlConnection|CoreDeviceControlConnection|ControlConnection)\b"#,
                "public extension 隐式公开方法返回 ControlConnection 或命名为 inputTransport / controlConnection"
            )
        ]
        for extMatch in extHeaderMatches {
            let openBraceOffset = extMatch.range.location + extMatch.range.length - 1
            guard let body = Self.extractBalancedBraceBody(in: stripped, openingBraceUTF16Offset: openBraceOffset) else {
                continue
            }
            let topLevelBody = Self.stripNestedBraceBodies(body)
            let extStartLine = Self.lineNumber(atUTF16Offset: extMatch.range.location, in: stripped)
            let nsTop = topLevelBody as NSString
            for rule in extMemberRules {
                for m in Self.allMatches(in: topLevelBody, pattern: rule.pattern) {
                    // 回溯当前成员头部（从上一个 `;` / `}` / 块起始到本匹配起点），若存在显式 internal/private/fileprivate 修饰则放行。
                    let prefix = nsTop.substring(to: m.range.location)
                    let lastDelimiter = prefix.lastIndex(where: { $0 == ";" || $0 == "}" })
                    let declPrefix = lastDelimiter.map { String(prefix[prefix.index(after: $0)...]) } ?? prefix
                    if Self.hasWordMatch(in: declPrefix, pattern: #"\b(?:internal|fileprivate|private)\b"#) {
                        continue
                    }
                    let offsetLine = Self.lineNumber(atUTF16Offset: m.range.location, in: topLevelBody) - 1
                    violations.append("\(relativePath):\(extStartLine + offsetLine) \(rule.label)")
                }
            }
        }
        return violations
    }

    @Test("PR 3b 防绕过静态守卫：生产代码彻底禁绝已删除的旧许可垫片、旧无护栏提权入口及遗留废弃标记（跨行全文本扫描）")
    func productionSourcesBanDeletedLegacyPermitShims() throws {
        let root = try Self.repositoryRootURL()
        let bannedRules: [(pattern: String, label: String)] = [
            (#"\bAtomicInputPermitBox\b"#, "AtomicInputPermitBox"),
            (#"\bSynchronousInputTransport\b"#, "SynchronousInputTransport"),
            (#"\bVerifiedInputCommand\b"#, "VerifiedInputCommand"),
            (#"\bReplayInputTransport\b"#, "ReplayInputTransport"),
            (#"\bInputPermit\b"#, "InputPermit"),
            (#"\brevokePermitAndDrain\b"#, "revokePermitAndDrain"),
            (#"\bsetTransport\s*\("#, "setTransport(_:)"),
            (#"\bupdateControl\s*\("#, "updateControl(state:capabilities:)"),
            (#"\bLegacyCompatShimState\b"#, "LegacyCompatShimState"),
            (#"\bLegacyTransportControlConnectionAdapter\b"#, "LegacyTransportControlConnectionAdapter"),
            (#"\bLegacyNoTransportPlaceholderConnection\b"#, "LegacyNoTransportPlaceholderConnection"),
            (#"\bLegacyIntentOwnershipPin\b"#, "LegacyIntentOwnershipPin"),
            (#"\bacceptLegacyZeroHeaderFrameMetadataIfEmpty\b"#, "acceptLegacyZeroHeaderFrameMetadataIfEmpty")
        ]
        let deprecatedAttrPattern = #"@available\s*\(\s*\*\s*,\s*deprecated\b"#

        // 自检：注释与纯字符串不误报，单行及跨行真实引用与跨行 @available(*, deprecated) 必被拦截。
        let safeSample = Self.stripSwiftCommentsAndStrings("""
        // AtomicInputPermitBox / ReplayInputTransport / updateControl(state: .ready)
        let doc = "SynchronousInputTransport setTransport(nil) @available(*, deprecated)"
        """)
        #expect(!bannedRules.contains { Self.hasWordMatch(in: safeSample, pattern: $0.pattern) })
        #expect(!Self.hasWordMatch(in: safeSample, pattern: deprecatedAttrPattern))
        for adversarial in [
            "let box = AtomicInputPermitBox()",
            "let t: any SynchronousInputTransport",
            "await session.updateControl(state: .ready)",
            "public func updateControl\n    (state: Bool) {}",
            "await session.setTransport\n    (nil)"
        ] {
            let stripped = Self.stripSwiftCommentsAndStrings(adversarial)
            #expect(
                bannedRules.contains { Self.hasWordMatch(in: stripped, pattern: $0.pattern) },
                "防绕过守卫应拦截旧垫片引用：\(adversarial)"
            )
        }
        let multilineDeprecated = Self.stripSwiftCommentsAndStrings("""
        @available(*,
                   deprecated)
        public func oldHelper() {}
        """)
        #expect(Self.hasWordMatch(in: multilineDeprecated, pattern: deprecatedAttrPattern))

        let guardedDirs = [
            root.appendingPathComponent("Packages/FlynKit/Sources"),
            root.appendingPathComponent("App/Flyn")
        ]
        var violations: [String] = []
        for dir in guardedDirs {
            let files = try Self.swiftFiles(under: dir)
            #expect(!files.isEmpty, "受保护目录不应为空：\(dir.path)")
            for file in files {
                let rel = file.path.replacingOccurrences(of: root.path + "/", with: "")
                let raw = try String(contentsOf: file, encoding: .utf8)
                let stripped = Self.stripSwiftCommentsAndStrings(raw)
                for rule in bannedRules {
                    for match in Self.allMatches(in: stripped, pattern: rule.pattern) {
                        let line = Self.lineNumber(atUTF16Offset: match.range.location, in: stripped)
                        violations.append("\(rel):\(line) 禁止残留已删除旧许可垫片 \(rule.label)")
                    }
                }
                if rel.hasPrefix("Packages/FlynKit/Sources/DeviceCore/") {
                    for match in Self.allMatches(in: stripped, pattern: deprecatedAttrPattern) {
                        let line = Self.lineNumber(atUTF16Offset: match.range.location, in: stripped)
                        violations.append("\(rel):\(line) DeviceCore 生产代码禁止保留 @available(*, deprecated) 过渡垫片")
                    }
                }
            }
        }
        #expect(violations.isEmpty, "PR 3b 旧垫片防回流守卫违规：\n\(violations.joined(separator: "\n"))")
    }

    @Test("PR 3b 防旁路静态守卫：桥接驱动禁止公开可写控制连接（含跨行与 public extension），且 CommitWriteCapability 严禁公开构造器")
    func bridgeDriversHideWritableConnectionsAndCapabilityRemainsInternal() throws {
        let root = try Self.repositoryRootURL()
        let bridgeFiles = [
            "Packages/FlynKit/Sources/AndroidBridge/ScrcpySessionDriver.swift",
            "Packages/FlynKit/Sources/AppleBridge/CoreDeviceDriver.swift",
            "Packages/FlynKit/Sources/AppleBridge/IPhoneMirroringSessionController.swift"
        ]

        // 自检：合法依赖注入 init 与 internal/private 成员不误报；单行、跨行与 public extension 暴露必被拦截。
        let safeBridgeSample = Self.stripSwiftCommentsAndStrings("""
        public actor SafeDriver {
            internal let controlConnection: any ControlConnection
            public init(initialConnection: (any ControlConnection)? = nil) {
                self.controlConnection = initialConnection!
            }
        }
        public extension SafeDriver {
            private var hiddenConn: any ControlConnection { controlConnection }
        }
        """)
        #expect(Self.scanBridgeWritableConnectionExposures(in: safeBridgeSample, relativePath: "Safe.swift").isEmpty)

        for badDecl in [
            "public final class ScrcpyControlConnection: ControlConnection {}",
            "public\nnonisolated let controlConnection: any ControlConnection",
            "public\nvar output: any ControlConnection { conn }",
            "public\nfunc leak()\n -> any ControlConnection { conn }",
            "public extension Example {\n    var output: any ControlConnection { controlConnection }\n}",
            "public extension Example {\n    func leak() -> CoreDeviceControlConnection { conn }\n}"
        ] {
            let stripped = Self.stripSwiftCommentsAndStrings(badDecl)
            #expect(
                !Self.scanBridgeWritableConnectionExposures(in: stripped, relativePath: "Bad.swift").isEmpty,
                "防旁路守卫应拦截：\(badDecl)"
            )
        }

        var violations: [String] = []
        for rel in bridgeFiles {
            let url = root.appendingPathComponent(rel)
            let raw = try String(contentsOf: url, encoding: .utf8)
            let stripped = Self.stripSwiftCommentsAndStrings(raw)
            violations.append(contentsOf: Self.scanBridgeWritableConnectionExposures(in: stripped, relativePath: rel))
        }

        // 校验 CommitWriteCapability 本体及整个 DeviceCore 目录内任何 extension 绝不存在 public init（防止外部模块伪造写入凭据）。
        let deviceCoreDir = root.appendingPathComponent("Packages/FlynKit/Sources/DeviceCore")
        let deviceCoreFiles = try Self.swiftFiles(under: deviceCoreDir)
        var foundInternalInit = false
        let publicInitPattern = #"\b(?:public|open)\b(?:\s+(?:convenience|required|nonisolated|@\w+(?:\([^)]*\))?))*\s+init\??\s*\("#
        for file in deviceCoreFiles {
            let rel = file.path.replacingOccurrences(of: root.path + "/", with: "")
            let stripped = Self.stripSwiftCommentsAndStrings(try String(contentsOf: file, encoding: .utf8))
            for classMatch in Self.allMatches(in: stripped, pattern: #"\bpublic\s+final\s+class\s+CommitWriteCapability\b[^{]*\{"#) {
                let openOffset = classMatch.range.location + classMatch.range.length - 1
                guard let body = Self.extractBalancedBraceBody(in: stripped, openingBraceUTF16Offset: openOffset) else { continue }
                let topLevel = Self.stripNestedBraceBodies(body)
                if Self.hasWordMatch(in: topLevel, pattern: publicInitPattern) {
                    violations.append("\(rel): CommitWriteCapability 禁止定义 public/open init")
                }
                if Self.hasWordMatch(in: topLevel, pattern: #"\binternal\s+init\s*\("#) {
                    foundInternalInit = true
                }
            }
            for extMatch in Self.allMatches(in: stripped, pattern: #"(?:\b(?:public|open)\s+)?extension\s+CommitWriteCapability\b[^{]*\{"#) {
                let header = (stripped as NSString).substring(with: extMatch.range)
                let isPublicExt = Self.hasWordMatch(in: header, pattern: #"\b(?:public|open)\s+extension\b"#)
                let openOffset = extMatch.range.location + extMatch.range.length - 1
                guard let body = Self.extractBalancedBraceBody(in: stripped, openingBraceUTF16Offset: openOffset) else { continue }
                let topLevel = Self.stripNestedBraceBodies(body)
                if Self.hasWordMatch(in: topLevel, pattern: publicInitPattern) {
                    violations.append("\(rel): extension CommitWriteCapability 禁止定义 public/open init")
                } else if isPublicExt {
                    let nsTop = topLevel as NSString
                    for m in Self.allMatches(in: topLevel, pattern: #"\binit\??\s*\("#) {
                        let prefix = nsTop.substring(to: m.range.location)
                        let lastDelim = prefix.lastIndex(where: { $0 == ";" || $0 == "}" })
                        let declPrefix = lastDelim.map { String(prefix[prefix.index(after: $0)...]) } ?? prefix
                        if !Self.hasWordMatch(in: declPrefix, pattern: #"\b(?:internal|fileprivate|private)\b"#) {
                            violations.append("\(rel): public extension CommitWriteCapability 禁止隐式公开 init")
                        }
                    }
                }
            }
        }
        #expect(foundInternalInit, "CommitWriteCapability 应保持 internal init")

        #expect(violations.isEmpty, "PR 3b 防旁路静态守卫违规：\n\(violations.joined(separator: "\n"))")
    }

    @Test("验证技能与功能地图完整性守卫：.agents/skills/verify-flyn 须具备有效入口、可执行脚本、无断链文档与 4 段式 Feature Map")
    func verificationSkillAndFeatureMapContract() throws {
        let root = try Self.repositoryRootURL()
        let skillRoot = root.appendingPathComponent(".agents/skills/verify-flyn")
        let skillMd = skillRoot.appendingPathComponent("SKILL.md")
        let helper = skillRoot.appendingPathComponent("scripts/verify-flyn.sh")
        let mapIndex = skillRoot.appendingPathComponent("features/README.md")

        #expect(FileManager.default.fileExists(atPath: skillMd.path), "缺少 \(skillMd.path)")
        #expect(FileManager.default.isExecutableFile(atPath: helper.path), "验证脚本不可执行或缺失：\(helper.path)")
        #expect(FileManager.default.fileExists(atPath: mapIndex.path), "缺少 Feature Map 索引：\(mapIndex.path)")

        let skillText = try String(contentsOf: skillMd, encoding: .utf8)
        #expect(skillText.hasPrefix("---\n"))
        #expect(skillText.contains("name: verify-flyn"))
        for section in ["## Launch", "## Doctor", "## Drive", "## Evidence", "## Cleanup"] {
            #expect(skillText.contains(section), "SKILL.md 缺少章节 \(section)")
        }

        let indexText = try String(contentsOf: mapIndex, encoding: .utf8)
        let regex = try NSRegularExpression(pattern: #"\]\(\./([a-z0-9-]+\.md)\)"#)
        let nsIndex = indexText as NSString
        let matches = regex.matches(in: indexText, range: NSRange(location: 0, length: nsIndex.length))
        #expect(matches.count >= 4, "Feature Map 至少应索引 4 个核心用户功能文件")

        let requiredH2 = [
            "## Sub-features",
            "## How to get to it (user POV)",
            "## Driving it with verify-flyn",
            "## Gotchas"
        ]
        var markdownFilesToCheckLinks: [URL] = [skillMd, mapIndex]
        for match in matches {
            let filename = nsIndex.substring(with: match.range(at: 1))
            let featureFile = skillRoot.appendingPathComponent("features/\(filename)")
            #expect(FileManager.default.fileExists(atPath: featureFile.path), "Feature Map 断链：\(filename)")
            markdownFilesToCheckLinks.append(featureFile)
            let text = try String(contentsOf: featureFile, encoding: .utf8)
            var lastPos = 0
            for heading in requiredH2 {
                let range = (text as NSString).range(of: heading)
                #expect(range.location != NSNotFound, "\(filename) 缺少章节 \(heading)")
                #expect(range.location >= lastPos, "\(filename) 章节顺序不符合契约：\(heading)")
                lastPos = range.location
            }
        }

        // 校验 .agents/skills/verify-flyn 下全部 Markdown 文档的本地相对链接（补齐 check-docs.cjs 未扫描 .agents 的覆盖面）
        let mdLinkRegex = try NSRegularExpression(pattern: #"\]\(([^)\s]+)\)"#)
        for mdFile in markdownFilesToCheckLinks {
            let mdText = try String(contentsOf: mdFile, encoding: .utf8)
            let nsMd = mdText as NSString
            let linkMatches = mdLinkRegex.matches(in: mdText, range: NSRange(location: 0, length: nsMd.length))
            let baseDir = mdFile.deletingLastPathComponent()
            for lm in linkMatches {
                let rawTarget = nsMd.substring(with: lm.range(at: 1))
                if rawTarget.hasPrefix("http://") || rawTarget.hasPrefix("https://") || rawTarget.hasPrefix("mailto:") || rawTarget.hasPrefix("#") {
                    continue
                }
                let cleanRel = rawTarget.components(separatedBy: "#").first ?? rawTarget
                guard !cleanRel.isEmpty else { continue }
                let resolved = baseDir.appendingPathComponent(cleanRel).standardizedFileURL
                #expect(
                    FileManager.default.fileExists(atPath: resolved.path),
                    "\(mdFile.lastPathComponent) 存在断链相对路径：\(rawTarget) -> \(resolved.path)"
                )
            }
        }
    }
}
