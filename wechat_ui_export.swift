#!/usr/bin/env swift
//
// wechat_ui_export.swift
//
// 通过 macOS 辅助功能接口（Accessibility API）读取 Mac 微信里某个会话的消息，
// 自动翻页直到最早一条，导出为 CSV / JSON。
// 只「读界面 + 滚动 + 点开聊天记录窗口」：不读微信进程内存、不解密数据库、不发送任何消息。
//
// 用法（先在微信主窗口里打开要导出的会话）：
//   swift wechat_ui_export.swift selftest                 逻辑自测（不需要微信）
//   swift wechat_ui_export.swift probe [--show-text]      探测微信窗口的界面结构（默认把文本脱敏）
//   swift wechat_ui_export.swift export [选项]            导出当前打开的会话
//   swift wechat_ui_export.swift recover <进度文件>       把截图识别模式留下的进度文件转成 CSV / JSON（见下）
//
// export 默认从该会话的「聊天记录」窗口采集：每行自带「年月日 时:分」，所以每条消息都有精确时间。
// 窗口没打开时脚本会自己点主窗口右上角的「聊天记录」按钮。
//
// 发送人：界面文本里不含发送人，所以脚本对「聊天记录」窗口截图，用系统自带的文字识别读出每行的昵称，
// 再映射成 me / other（自己的昵称取自主窗口左侧栏的头像按钮，单聊时对方就是会话名）。
// 截图由系统的 screencapture 写成临时文件，读进内存后立刻删除，不保留。
// 没有屏幕录制权限时照常导出，只是 sender 全部为 unknown。
//
// export 选项：
//   --name 名称          会话名（默认取自窗口标题）：用在输出文件名里；单聊时还靠它认出对方，改成别的名字时要同时给 --me-name
//   --out 目录           输出目录（默认 ./output）
//   --max-messages N     最多导出最近 N 条
//   --since yyyy-MM-dd   只导出该日期之后的消息
//   --me-name 昵称       自己在这个会话里显示的昵称（自动识别不对时指定，例如群里用了群昵称）
//   --no-sender          不识别发送人（不截图，更快）
//   --source main        改从主聊天窗口采集（时间只能取自分隔条，是近似值；不支持识别发送人）
//   --source ocr         强制使用截图识别模式（见下）
//   --list-index N / --list-id ID   手动指定消息列表（编号和标识符见 probe 输出）
//   --from-current       不先滚到最新一条，从当前位置开始采集（输出文件名会带上 _part-时分秒，不覆盖已有的导出）
//   --update             增量备份：只导出上次备份之后的消息（自动找输出目录里这个会话最近一次的导出，见下）
//   --update-from 文件   增量备份，并指定上次的导出文件（.json）
//   --continue           上次没采到最早一条就停了：接着它往更早采，并进上次的文件（见下）
//   --continue-from 文件 同上，并指定接着哪一份导出（.json）
//   --step N / --max-step N   每步滚动的起始 / 最大距离（点；默认按列表高度的 30% / 70%）
//   --delay 秒 / --idle-limit N   每步之后的等待时间 / 连续多少步滚不动就来回滚动确认是不是到头了（默认 8）
//
// probe 调试选项：--list-index N 列出某个列表的全部行；--click 标题 先点一下某个按钮；
//                 --visual 截图分析「聊天记录」窗口每行的版式。
//
// 增量备份（--update）：对同一个会话隔一段时间再备份时，只导出上次备份之后的新消息。
//   - 做法：读上次导出的 JSON 的末尾（最后 40 条）；照常从最新一条往更早采，采到比上次备份的末尾更早的二十来条就停；
//     再把这二十来条和上次备份的末尾按顺序整体比对，找到上次备份最后一条的位置，它之后的才写出来。
//     比对只看「同一分钟 + 正文大致相同」，容许文字识别差一两个字、折行位置不同、动画表情被认成图片。
//   - 上次的导出：--update 在输出目录里找 <会话名>_<日期>.json（包括带 _recovered、_update 的），文件头里的会话名要和
//     当前的相同，取最后一条消息最新的那一份；文件放在别处或改过名时用 --update-from <文件> 指定。
//     找不到时报错退出，不会悄悄变成全量导出。
//   - 接上了：写出 <会话名>_<日期>_update.csv / .json（已存在则 _update2、_update3…），里面只有新增的消息，序号接着上次
//     往下排；JSON 文件头多两项：update_of（接在哪一份后面）、first_index（第一条的序号）；complete 为 true，
//     表示和上次的备份接上了。上次的文件不改动。没有新消息时不写文件。
//   - 没接上（没采到上次备份的位置就被中断、窗口被挡住、指错了文件等）：采到的内容写成 <会话名>_part-时分秒_<日期> 分段文件，
//     complete 为 false，退出码 3。分段文件不会被 --update 当成基准，重新运行 --update 仍然接在上一份好的备份后面。
//   - 没给 --me-name 时沿用上次备份里自己的昵称（增量里可能只有一个人说话，没法靠两个昵称互相排除来判断）。
//   - 不能和 --since、--max-messages、--from-current、--verify-stream、--source main 同时用。
//   - 它不回头检查旧消息：上次备份之后才被撤回、删除的消息仍然留在旧文件里。
//   - 没跑完的增量留下的进度文件（<会话名>_update.progress.jsonl）用 recover 恢复出来的是分段文件；
//     要完成增量，直接重新运行 export --update 即可。
//
// 接着采（--continue，只支持截图识别模式）：上次的导出没采到最早一条就停了（按了 Ctrl+C、窗口被挡住、微信没响应……）时用。
//   - 运行 export --continue。「聊天记录」窗口最好留在停下的位置；关掉重开过（回到了最新一条）也可以：
//     脚本先快速往更早滚到上次停下的位置附近（只读日期、不采集），途中一直滚不动就改从当时的位置一步一步采。
//     到位后先往回（更新的方向）退两屏，让这次采集的开头和上次导出最早的一段重叠，再往更早采到头；
//     收尾时把重叠的部分对齐，只把比上次导出更早的消息并进上次的文件（CSV 和 JSON 都重写，先写临时文件再替换）。
//   - 文件里的消息按旧→新排、序号 1 是最早的一条，所以新采到的排在前面，整份文件的序号重新从 1 排起（原来的顺延）。
//   - 接着哪一份：--continue 在输出目录里找 <会话名>_<日期>.json（含 _recovered；不含增量文件和分段文件），取最近一次写出的；
//     放在别处或想接分段文件时用 --continue-from <文件>。增量文件（_update）不能接。
//   - 没接上（这次采集的开头和上次导出的内容没有重叠）：这次采到的写成 _part- 分段文件，上次的文件不动，退出码 3。
//   - 还没滚到上次停下的位置就停了（采到的都是上次已经有的）：不写文件，上次的文件不动，退出码 3，稍后再运行。
//   - 这次又没采到头：已采到的照样并进去，文件仍标成不完整，可以再运行 --continue。
//   - 进程被强杀时留下 <会话名>_continue.progress.jsonl，用 recover 恢复：会并进它接着的那份导出（要在同一个目录里）。
//   - 做过 --update 之后再对最初那份导出用 --continue：增量文件里的序号不会跟着改。
//
// 到头的判定（截图识别模式）：连着几步滚不动之后，脚本往回滚一小段再滚回来，这样确认两轮才报「已到最早一条」
//   （到头时因此要多等十几秒）。往回滚也没反应时最多等 30 秒，仍没反应就停下并标成不完整（「滚动没有反应」），
//   这时可以稍后用 --continue 接着采。画面和上一张截图接不上时（图片加载完把版面撑高了等），先按文字内容对位，
//   对不上再往回滚着找接点，都不行才记一个缺口。--trace-steps 逐步打印滚动和比对的数字（调试用）。
//
// 前提：系统设置 → 隐私与安全性 里给运行本脚本的终端 App 打开「辅助功能」；
//       要识别发送人还需打开「屏幕与系统音频录制」。
// 版式依赖：行内头像、昵称的位置按微信 4.2.1 实测写死（见 kHist* 常量），微信改版后可能要调整。
//
// 截图识别模式：微信在一部分账号下不向辅助功能接口开放界面内容（实测主窗口标题为「微信」的账号读不到，
// 标题为「WeChat」的账号可以）。这时 export 自动改用截图识别：先在微信里手动打开该会话的「聊天记录」窗口，
// 脚本对这个窗口一边滚动一边截图，用系统文字识别读出发送人、时间和正文。和直接读界面相比：
//   - 正文来自文字识别，可能有个别错字；输出多一列 ocr_conf（该条正文的最低识别置信度，0.3 / 0.5 / 1.0）
//   - 单独发的表情符号标成 [表情符号]，夹在文字里的会丢失（通常变成空格）；图片、视频、动画表情只有占位
//     （[图片] / [视频] / [动画表情]），图片里的字不算正文；链接 / 文件 / 转发的聊天记录等卡片保留卡片上的文字
//   - 认不出自己的昵称：单聊自动判断，群聊需要 --me-name
//   - 必须有「屏幕与系统音频录制」权限；窗口要完整露在屏幕上、不被别的窗口挡住，最好放在高分屏（内建显示屏）上；
//     导出期间鼠标会被脚本移动，请不要操作电脑。速度大约每秒 5 条，记录很多时要跑很久：
//     可以用 --since / --max-messages 分段，或者按 Ctrl+C 提前结束（已采集的部分照常写出）
//   - 边采边写：一条消息确定下来（它后面的内容已经滚出半屏以上）就追加到 <输出目录>/<会话名>.progress.jsonl，
//     并从内存里丢掉，脚本自己留在内存里的只有最近一屏左右的内容。结束时（采到头、到了 --max-messages / --since、
//     按 Ctrl+C）从这个文件生成 CSV / JSON，再把它删掉（加 --keep-progress 则保留）。
//     进程被强杀或断电时进度文件会留下来，用 recover 把它转成 CSV / JSON：
//       swift wechat_ui_export.swift recover "output/<会话名>.progress.jsonl"
//           [--out 目录] [--name 名称] [--me-name 昵称] [--since yyyy-MM-dd] [--max-messages N]
//     recover 不修改也不删除进度文件，结果里 complete 为 false（采集没有正常结束时）。目标文件已存在时文件名加 _recovered。
//     下次导出同一个会话时如果上次的进度文件还在，会被改名成 <会话名>.<时间>.progress.jsonl 保留，不覆盖。
//     进度文件里是聊天原文（文字识别的原始结果），格式见「进度文件」一节的注释。
//   - 可用的选项：--name --out --max-messages --since --me-name --from-current --update --update-from --continue --continue-from
//     --delay --idle-limit --keep-progress --trace-steps，
//     --max-step N（每步最多滚动多少点，默认大半屏），--debug-layout（结束时列出非文字、低置信度的消息，正文脱敏），
//     --verify-stream（调试用：另外留一份全量数据，结束时用一次性处理的做法再算一遍，和边采边写写出的文件逐字节比较，
//     不一致时退出码为 5；内存占用会随条数增长，只用于小范围核对）
//   - 版式（列表起点、头像和日期的位置、卡片宽度）按微信 4.2.1 实测写死，见 kOcr* 常量
// 也可以用 --source ocr 在能读界面的账号上强制使用这个模式（用来对比两种方式的结果）。
// 直接用 swift 运行是不带优化的，截图识别模式下会慢一些；记录多时建议先编译：
//   swiftc -O wechat_ui_export.swift -o wechat_ui_export && ./wechat_ui_export export

import Cocoa
import ApplicationServices
import Vision

let kWeChatBundleID = "com.tencent.xinWeChat"

// MARK: - 纯逻辑：正则、时间标签解析、拼接去重、序列化

struct RegexMatch {
    let groups: [String]
    let range: NSRange
}

var gRegexCache: [String: NSRegularExpression] = [:]

func regexFirst(_ pattern: String, _ s: String) -> RegexMatch? {
    let re: NSRegularExpression
    if let cached = gRegexCache[pattern] {
        re = cached
    } else {
        guard let made = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        gRegexCache[pattern] = made
        re = made
    }
    let ns = s as NSString
    guard let m = re.firstMatch(in: s, options: [], range: NSRange(location: 0, length: ns.length)) else { return nil }
    var groups: [String] = []
    for i in 0..<m.numberOfRanges {
        let r = m.range(at: i)
        groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
    }
    return RegexMatch(groups: groups, range: m.range)
}

struct ParsedTime: Equatable {
    let date: Date
    let hasTime: Bool
}

let kWeekdayCN: [String: Int] = ["日": 1, "天": 1, "一": 2, "二": 3, "三": 4, "四": 5, "五": 6, "六": 7]
let kWeekdayEN: [String: Int] = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]

func makeDay(_ y: Int, _ m: Int, _ d: Int, _ cal: Calendar) -> Date? {
    guard (1...12).contains(m), (1...31).contains(d) else { return nil }
    var c = DateComponents()
    c.year = y
    c.month = m
    c.day = d
    guard let date = cal.date(from: c) else { return nil }
    let back = cal.dateComponents([.year, .month, .day], from: date)
    return (back.year == y && back.month == m && back.day == d) ? date : nil
}

/// 解析微信界面上的时间标签，例如「14:20」「昨天 09:05」「星期三 下午2:20」「2025年3月2日 18:05」。
/// 整个字符串必须都是时间标签才算数，普通消息（如「明天 14:20 开会」）返回 nil。
func parseTimeLabel(_ raw: String, now: Date, calendar cal: Calendar) -> ParsedTime? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.isEmpty || s.count > 32 { return nil }

    var hour = 0
    var minute = 0
    var hasTime = false
    if let m = regexFirst("(凌晨|早上|上午|中午|下午|晚上)?\\s*(\\d{1,2})[:：](\\d{2})\\s*(AM|PM)?\\s*$", s) {
        guard var h = Int(m.groups[2]), let mi = Int(m.groups[3]), h <= 23, mi <= 59 else { return nil }
        switch m.groups[1] {
        case "下午", "晚上": if h < 12 { h += 12 }
        case "中午": if h < 11 { h += 12 }
        case "凌晨", "早上", "上午": if h == 12 { h = 0 }
        default: break
        }
        let ampm = m.groups[4].uppercased()
        if ampm == "PM", h < 12 { h += 12 }
        if ampm == "AM", h == 12 { h = 0 }
        guard h <= 23 else { return nil }
        hour = h
        minute = mi
        hasTime = true
        s = (s as NSString).replacingCharacters(in: m.range, with: "").trimmingCharacters(in: .whitespaces)
    }

    let today = cal.startOfDay(for: now)
    let lower = s.lowercased()
    let weekdaySuffix = "(?:\\s*(?:星期|周|礼拜)[一二三四五六日天])?"
    var day: Date?

    func lastWeekday(_ target: Int) -> Date? {
        let cur = cal.component(.weekday, from: today)
        var back = (cur - target + 7) % 7
        if back == 0 { back = 7 }
        return cal.date(byAdding: .day, value: -back, to: today)
    }
    func monthDay(_ m: Int, _ d: Int) -> Date? {
        let y = cal.component(.year, from: today)
        guard let cand = makeDay(y, m, d, cal) else { return makeDay(y - 1, m, d, cal) }
        return cand > today ? makeDay(y - 1, m, d, cal) : cand
    }

    if s.isEmpty {
        guard hasTime else { return nil }
        day = today
    } else if s == "今天" || lower == "today" {
        day = today
    } else if s == "昨天" || lower == "yesterday" {
        day = cal.date(byAdding: .day, value: -1, to: today)
    } else if s == "前天" {
        day = cal.date(byAdding: .day, value: -2, to: today)
    } else if let m = regexFirst("^(?:星期|周|礼拜)([一二三四五六日天])$", s), let wd = kWeekdayCN[m.groups[1]] {
        day = lastWeekday(wd)
    } else if let m = regexFirst("^(sun|mon|tue|wed|thu|fri|sat)[a-z]*$", lower), let wd = kWeekdayEN[m.groups[1]] {
        day = lastWeekday(wd)
    } else if let m = regexFirst("^(\\d{4})年(\\d{1,2})月(\\d{1,2})日" + weekdaySuffix + "$", s) {
        day = makeDay(Int(m.groups[1])!, Int(m.groups[2])!, Int(m.groups[3])!, cal)
    } else if let m = regexFirst("^(\\d{1,2})月(\\d{1,2})日" + weekdaySuffix + "$", s) {
        day = monthDay(Int(m.groups[1])!, Int(m.groups[2])!)
    } else if let m = regexFirst("^(\\d{4})[/\\-.](\\d{1,2})[/\\-.](\\d{1,2})$", s) {
        day = makeDay(Int(m.groups[1])!, Int(m.groups[2])!, Int(m.groups[3])!, cal)
    } else if let m = regexFirst("^(\\d{2})[/\\-.](\\d{1,2})[/\\-.](\\d{1,2})$", s) {
        day = makeDay(2000 + Int(m.groups[1])!, Int(m.groups[2])!, Int(m.groups[3])!, cal)
    } else if let m = regexFirst("^(\\d{1,2})[/\\-](\\d{1,2})$", s) {
        day = monthDay(Int(m.groups[1])!, Int(m.groups[2])!)
    } else {
        return nil
    }

    guard let d = day, let full = cal.date(bySettingHour: hour, minute: minute, second: 0, of: d) else { return nil }
    return ParsedTime(date: full, hasTime: hasTime)
}

struct MergeOutcome: Equatable {
    var added: Int      // 新增（更早）的行数
    var overlap: Int    // 与已采集内容重叠的行数
    var gap: Bool       // 与已采集内容完全接不上
    var jumped: Bool    // 视图跳到了已采集范围的内部
    var offset: Int = 0 // 合并后 visible[k] 对应 acc[offset + k]（k 在重叠/新增范围内）
}

/// 把向上滚动后看到的一屏（visible，旧→新）拼到已采集内容（acc，旧→新）的前面。
/// 用「visible 的尾部 == acc 的头部」的最长重叠来对齐，而不是只比对单条文本。
/// gap 时不修改 acc，由调用方决定重试还是接受缺口。
func mergeOlder<T: Equatable>(_ acc: inout [T], _ visible: [T]) -> MergeOutcome {
    let n = visible.count
    if n == 0 { return MergeOutcome(added: 0, overlap: 0, gap: false, jumped: false) }
    if acc.isEmpty {
        acc = visible
        return MergeOutcome(added: n, overlap: 0, gap: false, jumped: false)
    }
    for i in 0..<n {
        let len = n - i
        if len > acc.count { continue }
        var ok = true
        for j in 0..<len where visible[i + j] != acc[j] {
            ok = false
            break
        }
        if ok {
            acc.insert(contentsOf: visible[0..<i], at: 0)
            return MergeOutcome(added: i, overlap: len, gap: false, jumped: false)
        }
    }
    if let first = visible.first {
        var off = 1
        while off < acc.count {
            if acc[off] == first {
                let len = min(n, acc.count - off)
                var ok = true
                for j in 0..<len where visible[j] != acc[off + j] {
                    ok = false
                    break
                }
                if ok { return MergeOutcome(added: 0, overlap: len, gap: false, jumped: true, offset: off) }
            }
            off += 1
        }
    }
    return MergeOutcome(added: 0, overlap: 0, gap: true, jumped: false)
}

func csvField(_ s: String) -> String {
    let needsQuote = s.unicodeScalars.contains { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }
    return needsQuote ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s
}

func jsonString(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if u.value < 0x20 {
                out += String(format: "\\u%04x", u.value)
            } else {
                out.unicodeScalars.append(u)
            }
        }
    }
    return out + "\""
}

/// 把文本变成「形状」：汉字→汉，字母→a，数字→9，其余非 ASCII 符号→□，用于在不暴露内容的前提下看结构。
func maskText(_ s: String, limit: Int = 36) -> String {
    var out = ""
    var n = 0
    for ch in s {
        if n >= limit {
            out += "…"
            break
        }
        n += 1
        if ch.isNewline {
            out += "⏎"
        } else if ch.isNumber {
            out += "9"
        } else if ch.isLetter {
            out += ch.isASCII ? "a" : "汉"
        } else if ch.isASCII || ch.isPunctuation || ch.isWhitespace {
            out.append(ch)
        } else {
            out += "□"
        }
    }
    return out + "(\(s.count)字)"
}

func sampleIndexes(_ count: Int, head: Int, tail: Int) -> [Int] {
    var set = Set<Int>()
    for i in 0..<min(head, count) { set.insert(i) }
    for i in max(0, count - tail)..<count { set.insert(i) }
    return set.sorted()
}

func sanitizeFileName(_ s: String) -> String {
    let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\n\r\t")
    var out = String(String.UnicodeScalarView(s.unicodeScalars.map { bad.contains($0) ? "_" : $0 }))
    out = out.trimmingCharacters(in: .whitespaces)
    if out.count > 60 { out = String(out.prefix(60)) }
    return out.isEmpty ? "chat" : out
}

// MARK: - 消息行模型与后处理

/// 数据来源。
/// history =「聊天记录」窗口：每行文本是「内容 + 日期时间」，从上到下为新→旧。
/// main    = 主聊天窗口：每行只有内容，从上到下为旧→新，时间只出现在分隔条里。
struct SourceProfile {
    let name: String
    let listID: String
    let newestFirst: Bool
    let inlineTime: Bool
}

let kHistorySource = SourceProfile(name: "history", listID: "chat_log_message_list", newestFirst: true, inlineTime: true)
let kMainSource = SourceProfile(name: "main", listID: "chat_message_list", newestFirst: false, inlineTime: false)

struct Row: Equatable {
    var text: String
    var frame: CGRect? = nil
    var senderName: String = ""    // 截图识别出的发送人昵称（界面文本里不含发送人）
    var senderSeen: Bool = false   // 是否已经做过发送人识别（识别不出时 senderName 为空）
    var isGap: Bool = false

    // 拼接对齐只看文本，不看位置和发送人（位置随滚动变化，发送人可能稍后才判断出来）
    static func == (a: Row, b: Row) -> Bool {
        return a.text == b.text && a.isGap == b.isGap
    }
}

struct Message {
    var index: Int
    var time: String         // ISO 8601，精确到分钟
    var timeSource: String   // exact = 该行自带时间；separator = 取自上方最近的时间分隔条（近似）；空 = 没有时间
    var sender: String       // me / other / system / unknown
    var senderName: String
    var type: String
    var content: String
    var date: Date?
    var conf: Float? = nil   // 截图识别模式下，正文文字识别的最低置信度
}

let kNonTextPlaceholder = "[非文字消息]"

let kTypeMap: [String: String] = [
    "图片": "image", "视频": "video", "语音": "voice", "文件": "file", "链接": "link", "动画表情": "sticker",
    "表情": "sticker", "位置": "location", "名片": "card", "聊天记录": "forward", "转账": "transfer",
    "红包": "red_packet", "音乐": "music", "小程序": "miniprogram", "视频号": "channels",
    "photo": "image", "image": "image", "video": "video", "voice": "voice", "file": "file", "link": "link",
    "sticker": "sticker", "location": "location",
]

func guessType(_ content: String) -> String {
    if content == kNonTextPlaceholder { return "non_text" }
    if let m = regexFirst("^\\[([^\\]\\n]{1,10})\\]", content), let t = kTypeMap[m.groups[1].lowercased()] { return t }
    if regexFirst("^.{0,40}撤回了一条消息$", content) != nil { return "system" }
    return "text"
}

func isoString(_ date: Date, _ cal: Calendar) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = cal.timeZone
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
    return f.string(from: date)
}

/// 把「内容 2026年12月9日 18:05」拆成内容和时间。拆不出时间时原样返回。
func splitInlineTime(_ title: String, now: Date, calendar cal: Calendar) -> (content: String, time: ParsedTime?) {
    let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let period = "(?:凌晨|早上|上午|中午|下午|晚上)?\\s*"
    let patterns = [
        // 微信 4.x「聊天记录」窗口实际使用的格式：完整日期 + 时间
        "(?s)^(.*?)\\s*(\\d{4}年\\d{1,2}月\\d{1,2}日\\s+" + period + "\\d{1,2}[:：]\\d{2})$",
        // 兜底：相对日期 + 时间
        "(?s)^(.*?)\\s*((?:今天|昨天|前天|(?:星期|周)[一二三四五六日天]|\\d{1,2}月\\d{1,2}日)\\s+" + period + "\\d{1,2}[:：]\\d{2})$",
    ]
    for pattern in patterns {
        if let m = regexFirst(pattern, t), let p = parseTimeLabel(m.groups[2], now: now, calendar: cal), p.hasTime {
            return (m.groups[1].trimmingCharacters(in: .whitespacesAndNewlines), p)
        }
    }
    return (t, nil)
}

/// 昵称归一化：只保留字母和数字并转小写，忽略空格、标点和表情（文字识别常在这些地方出入）。
func normalizeName(_ s: String) -> String {
    return String(s.lowercased().filter { $0.isLetter || $0.isNumber })
}

func editDistance(_ a: String, _ b: String) -> Int {
    let x = Array(a)
    let y = Array(b)
    if x.isEmpty { return y.count }
    if y.isEmpty { return x.count }
    var prev = Array(0...y.count)
    for i in 1...x.count {
        var cur = [i] + Array(repeating: 0, count: y.count)
        for j in 1...y.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
        }
        prev = cur
    }
    return prev[y.count]
}

/// 识别出的昵称与已知名字是否指同一个人：归一化后相等；或较长的名字被截断（前缀相同）；
/// 或 5 个字以上的名字只差个别字符。短名字必须完全相等，避免「小明」「小红」被当成一个人。
func namesMatch(_ a: String, _ b: String) -> Bool {
    let x = normalizeName(a)
    let y = normalizeName(b)
    if x.isEmpty || y.isEmpty { return false }
    if x == y { return true }
    let (short, long) = x.count <= y.count ? (x, y) : (y, x)
    if short.count >= 6 && long.hasPrefix(short) { return true }
    return editDistance(x, y) <= long.count / 5
}

/// 把识别出的昵称映射成 (sender, sender_name)。
/// ownName 是自己的昵称（已知时），chatName 是会话名（单聊时就是对方的名字）。
func classifySenders(_ names: [String], chatName: String, ownName: String?) -> [String: (sender: String, name: String)] {
    var out: [String: (sender: String, name: String)] = [:]
    let distinct = Array(Set(names.filter { !$0.isEmpty }))
    var ownMatched = false
    for n in distinct {
        if let own = ownName, namesMatch(n, own) {
            out[n] = ("me", own)
            ownMatched = true
        } else if namesMatch(n, chatName) {
            out[n] = ("other", chatName)
        } else {
            out[n] = ("other", n)
        }
    }
    // 没认出自己，但一共只有两个人且其中一个就是会话名：这是单聊，另一个人就是自己
    if !ownMatched, distinct.count == 2 {
        let peers = distinct.filter { namesMatch($0, chatName) }
        if peers.count == 1, let me = distinct.first(where: { $0 != peers[0] }) {
            out[me] = ("me", ownName ?? me)
        }
    }
    return out
}

/// rows 为旧→新。
/// history 来源：每行自带时间。main 来源：时间分隔条不单独成为消息，而是作为其后消息的近似时间。
func buildMessages(rows: [Row], source: SourceProfile, now: Date, calendar cal: Calendar,
                   chatName: String, ownName: String?) -> [Message] {
    var out: [Message] = []
    var sepDate: Date?
    let senders = classifySenders(rows.map { $0.senderName }, chatName: chatName, ownName: ownName)
    for row in rows {
        if row.isGap {
            out.append(Message(index: 0, time: "", timeSource: "", sender: "system", senderName: "", type: "gap",
                               content: "[导出缺口：此处可能有未采集到的消息]", date: nil))
            sepDate = nil
            continue
        }
        var content = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var date: Date?
        var timeSource = ""
        if source.inlineTime {
            let sp = splitInlineTime(row.text, now: now, calendar: cal)
            content = sp.content
            date = sp.time?.date
            if date != nil { timeSource = "exact" }
        } else {
            if let p = parseTimeLabel(content, now: now, calendar: cal), p.hasTime {
                sepDate = p.date
                continue
            }
            date = sepDate
            if date != nil { timeSource = "separator" }
        }
        if content.isEmpty { content = kNonTextPlaceholder }
        var type = guessType(content)
        var sender = "unknown"
        var name = ""
        if let s = senders[row.senderName] {
            sender = s.sender
            name = s.name
            if type == "system" { type = "text" }   // 有发送人的就是普通消息，不是系统提示
        } else if type == "system" {
            sender = "system"
        }
        out.append(Message(index: 0, time: date.map { isoString($0, cal) } ?? "", timeSource: timeSource,
                           sender: sender, senderName: name, type: type, content: content, date: date))
    }
    for i in out.indices { out[i].index = i + 1 }
    return out
}

func csvHeader(withConf: Bool) -> String {
    return "index,time,time_source,sender,sender_name,type,content" + (withConf ? ",ocr_conf" : "")
}

func csvLine(_ m: Message, withConf: Bool) -> String {
    var cols = [String(m.index), m.time, m.timeSource, m.sender, m.senderName, m.type, m.content]
    if withConf { cols.append(m.conf.map { String(format: "%.1f", $0) } ?? "") }
    return cols.map(csvField).joined(separator: ",")
}

func renderCSV(_ msgs: [Message]) -> String {
    let withConf = msgs.contains { $0.conf != nil }
    var out = "\u{FEFF}" + csvHeader(withConf: withConf) + "\r\n"
    for m in msgs { out += csvLine(m, withConf: withConf) + "\r\n" }
    return out
}

func jsonHead(meta: [(String, String)]) -> String {
    var s = "{\n"
    for (k, v) in meta { s += "  \(jsonString(k)): \(v),\n" }
    s += "  \"messages\": [\n"
    return s
}

func jsonItem(_ m: Message) -> String {
    var fields: [(String, String)] = [
        ("index", String(m.index)),
        ("time", jsonString(m.time)),
        ("time_source", jsonString(m.timeSource)),
        ("sender", jsonString(m.sender)),
        ("sender_name", jsonString(m.senderName)),
        ("type", jsonString(m.type)),
        ("content", jsonString(m.content)),
    ]
    if let c = m.conf { fields.append(("ocr_conf", String(format: "%.1f", c))) }
    return "    {" + fields.map { "\(jsonString($0.0)): \($0.1)" }.joined(separator: ", ") + "}"
}

let kJSONTail = "\n  ]\n}\n"

func renderJSON(_ msgs: [Message], meta: [(String, String)]) -> String {
    return jsonHead(meta: meta) + msgs.map(jsonItem).joined(separator: ",\n") + kJSONTail
}

// MARK: - 逐条写出（不要求全部消息同时在内存里）

struct ExportError: LocalizedError {
    let message: String
    var errorDescription: String? { return message }
}

/// --since / --max-messages 的筛选，语义只写在这一处。
/// 消息按旧→新走两遍：第一遍 count 数出总数，seal 之后第二遍 admit 给出要写出的那些并编好号。
/// 缺口标记没有时间，--since 筛不掉它；--max-messages 取最新的 N 条，缺口标记也占名额。
final class ExportFilter {
    let since: Date?
    let maxMessages: Int?
    private(set) var passed = 0          // 通过 --since 的条数
    private(set) var kept = 0            // 最终写出的条数
    private(set) var withConf = false    // 写出的消息里有没有带识别置信度的（决定 CSV 有没有 ocr_conf 列）
    var indexOffset = 0                  // 序号从 indexOffset + 1 开始（增量备份接着上次的序号往下排）
    private var lastConf = -1
    private var skip = 0
    private var seen = 0

    init(since: Date?, maxMessages: Int?) {
        self.since = since
        self.maxMessages = maxMessages
    }

    private func passes(_ date: Date?) -> Bool {
        guard let s = since, let d = date else { return true }
        return d >= s
    }

    func count(date: Date?, hasConf: Bool) {
        guard passes(date) else { return }
        if hasConf { lastConf = passed }
        passed += 1
    }

    func seal() {
        skip = 0
        if let m = maxMessages, passed > max(0, m) { skip = passed - max(0, m) }
        kept = passed - skip
        withConf = lastConf >= skip
        seen = 0
    }

    func admit(_ m: Message) -> Message? {
        guard passes(m.date) else { return nil }
        seen += 1
        guard seen > skip else { return nil }
        var out = m
        out.index = seen - skip + indexOffset
        return out
    }
}

/// 带缓冲的文件写入：先写到 .tmp，commit 时才改名成正式文件，中途失败不会留下半截的正式文件。
final class BufferedFileWriter {
    let path: String
    private let tmpPath: String
    private var handle: FileHandle?
    private var buffer = Data()

    init(path: String) throws {
        self.path = path
        tmpPath = path + ".tmp"
        guard FileManager.default.createFile(atPath: tmpPath, contents: nil),
              let h = FileHandle(forWritingAtPath: tmpPath) else {
            throw ExportError(message: "无法创建 \(path)")
        }
        handle = h
    }

    func write(_ s: String) throws {
        buffer.append(Data(s.utf8))
        if buffer.count >= 1 << 16 { try flush() }
    }

    private func flush() throws {
        guard !buffer.isEmpty, let h = handle else { return }
        try h.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func commit() throws {
        try flush()
        try handle?.synchronize()
        try handle?.close()
        handle = nil
        if rename(tmpPath, path) != 0 { throw ExportError(message: "无法写入 \(path)") }
    }

    func abort() {
        try? handle?.close()
        handle = nil
        try? FileManager.default.removeItem(atPath: tmpPath)
    }
}

/// 逐条写出 CSV 和 JSON，同时累计汇总用的数字。消息按旧→新给入，已经编好号。
final class ExportSink {
    private let csv: BufferedFileWriter
    private let json: BufferedFileWriter
    private let withConf: Bool
    private var prevDate: Date?
    private(set) var count = 0
    private(set) var dated = 0
    private(set) var inversions = 0
    private(set) var firstTime = ""
    private(set) var lastTime = ""
    private(set) var byType: [String: Int] = [:]
    private(set) var bySender: [String: Int] = [:]
    private(set) var byName: [String: (sender: String, count: Int)] = [:]
    private(set) var unknown = 0

    init(csvPath: String, jsonPath: String, meta: [(String, String)], withConf: Bool) throws {
        let c = try BufferedFileWriter(path: csvPath)
        let j: BufferedFileWriter
        do {
            j = try BufferedFileWriter(path: jsonPath)
        } catch {
            c.abort()
            throw error
        }
        csv = c
        json = j
        self.withConf = withConf
        try csv.write("\u{FEFF}" + csvHeader(withConf: withConf) + "\r\n")
        try json.write(jsonHead(meta: meta))
    }

    func write(_ m: Message) throws {
        try csv.write(csvLine(m, withConf: withConf) + "\r\n")
        try json.write((count == 0 ? "" : ",\n") + jsonItem(m))
        count += 1
        if let d = m.date {
            dated += 1
            if let p = prevDate, d < p { inversions += 1 }
            prevDate = d
        }
        if !m.time.isEmpty {
            if firstTime.isEmpty { firstTime = m.time }
            lastTime = m.time
        }
        byType[m.type, default: 0] += 1
        bySender[m.sender, default: 0] += 1
        if !m.senderName.isEmpty {
            if let e = byName[m.senderName] {
                byName[m.senderName] = (e.sender, e.count + 1)
            } else {
                byName[m.senderName] = (m.sender, 1)
            }
        }
        if m.sender == "unknown" { unknown += 1 }
    }

    func commit() throws {
        try json.write(kJSONTail)
        try csv.commit()
        try json.commit()
    }

    func abort() {
        csv.abort()
        json.abort()
    }
}

// MARK: - 辅助功能接口封装

func axCopy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

func axStr(_ el: AXUIElement, _ attr: String) -> String? {
    return axCopy(el, attr) as? String
}

func axChildren(_ el: AXUIElement, _ attr: String = "AXChildren") -> [AXUIElement] {
    guard let v = axCopy(el, attr) else { return [] }
    return (v as? [AXUIElement]) ?? []
}

func axChildCount(_ el: AXUIElement) -> Int {
    var count: CFIndex = 0
    return AXUIElementGetAttributeValueCount(el, "AXChildren" as CFString, &count) == .success ? count : 0
}

func rectFrom(_ p: AnyObject?, _ s: AnyObject?) -> CGRect? {
    guard let p = p, let s = s,
          CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    var sz = CGSize.zero
    guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
    return CGRect(origin: pt, size: sz)
}

func axFrame(_ el: AXUIElement) -> CGRect? {
    return rectFrom(axCopy(el, "AXPosition"), axCopy(el, "AXSize"))
}

/// 一次取多个属性，减少跨进程调用；失败时退回逐个读取。
func axMulti(_ el: AXUIElement, _ attrs: [String]) -> [AnyObject?] {
    var values: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, attrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values)
    if err == .success, let arr = values as? [AnyObject], arr.count == attrs.count {
        return arr.map { v -> AnyObject? in
            if v is NSNull { return nil }
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
    }
    return attrs.map { axCopy(el, $0) }
}

func axNames(_ el: AXUIElement, actions: Bool = false) -> [String] {
    var names: CFArray?
    let err = actions ? AXUIElementCopyActionNames(el, &names) : AXUIElementCopyAttributeNames(el, &names)
    guard err == .success, let arr = names as? [String] else { return [] }
    return arr
}

func ensureTrusted(prompt: Bool) -> Bool {
    return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
}

func printPermissionHelp() {
    print("""
    ✗ 当前终端没有「辅助功能」权限，无法读取微信窗口。
      请打开：系统设置 → 隐私与安全性 → 辅助功能，
      给运行本脚本的终端 App（例如 Visual Studio Code / 终端 / iTerm）打开开关，然后重新运行。
    """)
}

func findWeChat() -> (NSRunningApplication, AXUIElement)? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: kWeChatBundleID).first else { return nil }
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(el, 3.0)
    return (app, el)
}

func axWindows(_ appEl: AXUIElement) -> [AXUIElement] {
    let w = axChildren(appEl, "AXWindows")
    return w.isEmpty ? axChildren(appEl).filter { axStr($0, "AXRole") == "AXWindow" } : w
}

func bringToFront(_ app: NSRunningApplication, _ appEl: AXUIElement) {
    app.activate(options: [.activateAllWindows])
    AXUIElementSetAttributeValue(appEl, "AXFrontmost" as CFString, kCFBooleanTrue)
    if let w = axWindows(appEl).first {
        AXUIElementPerformAction(w, "AXRaise" as CFString)
    }
}

/// 在窗口里（不进入列表内部）按角色和标题找一个控件。
func findElement(_ appEl: AXUIElement, role: String, title: String) -> AXUIElement? {
    var found: AXUIElement?
    var nodes = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
        if found != nil || nodes > 8000 || depth > 30 { return }
        nodes += 1
        let v = axMulti(el, ["AXRole", "AXTitle", "AXDescription"])
        let r = (v[0] as? String) ?? ""
        if r == role, (v[1] as? String) == title || (v[2] as? String) == title {
            found = el
            return
        }
        if kListRoles.contains(r) { return }
        for c in axChildren(el) { walk(c, depth + 1) }
    }
    for w in axWindows(appEl) { walk(w, 0) }
    return found
}

func clickCenter(_ el: AXUIElement) -> Bool {
    guard let f = axFrame(el), f.width > 0, f.height > 0 else { return false }
    let p = CGPoint(x: f.midX, y: f.midY)
    guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left),
          let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left) else { return false }
    down.post(tap: .cghidEventTap)
    usleep(60_000)
    up.post(tap: .cghidEventTap)
    return true
}

/// 点一下控件：优先用辅助功能的 AXPress，不支持时退回到在控件中心模拟鼠标点击。
func press(_ el: AXUIElement) -> Bool {
    if AXUIElementPerformAction(el, "AXPress" as CFString) == .success { return true }
    return clickCenter(el)
}

func fmtRect(_ r: CGRect?) -> String {
    guard let r = r else { return "frame=?" }
    return "frame=(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height)))"
}

let kListRoles: Set<String> = ["AXList", "AXTable", "AXOutline"]

struct ListInfo {
    let el: AXUIElement
    let role: String
    let title: String
    let desc: String
    let ident: String
    let frame: CGRect?
    let childCount: Int
    let path: String
}

/// 微信在某些账号下不向辅助功能接口暴露界面内容：窗口下面只有标题栏的几个按钮。
/// 数一数各窗口里的节点，不到 limit 个就认为界面被隐藏了（正常的聊天窗口有几十个以上）。
/// 按每个窗口的节点数判断界面是不是读不到。读不到的账号下每个窗口只有标题栏的几个节点（实测 3～6 个），
/// 能读到时主窗口有几十个以上。必须按窗口分别看：窗口开得多了，几个空窗口加起来也有二三十个节点。
func looksHidden(nodesPerWindow: [Int], limit: Int = 15) -> Bool {
    return !nodesPerWindow.contains { $0 >= limit }
}

func interfaceHidden(_ appEl: AXUIElement, limit: Int = 15) -> Bool {
    var counts: [Int] = []
    for w in axWindows(appEl) {
        var n = 0
        func walk(_ el: AXUIElement, _ depth: Int) {
            if n >= limit || depth > 12 { return }
            n += 1
            for k in axChildren(el) { walk(k, depth + 1) }
        }
        walk(w, 0)
        counts.append(n)
    }
    return looksHidden(nodesPerWindow: counts, limit: limit)
}

func printHiddenHelp() {
    print("""
    ✗ 微信没有向辅助功能接口开放界面内容（窗口里只能看到标题栏按钮），读不到会话和消息的文本。
      这不是权限问题：同一台电脑、同一个微信安装包，换一个账号登录就能读到。
      实测（微信 4.2.1）：主窗口标题是「WeChat」的账号能读到，标题是「微信」的账号读不到；
      重启微信、切到前台、反复读取都没有用。
      这种情况下 export 会自动改用截图识别：请先在微信里手动打开该会话的「聊天记录」窗口，再运行 export。
    """)
}

/// 找出窗口里所有列表类容器（不进入列表内部）。probe 与 export 用同一套编号。
func surveyLists(_ appEl: AXUIElement, maxDepth: Int = 40, maxNodes: Int = 20000) -> [ListInfo] {
    var out: [ListInfo] = []
    var nodes = 0
    func walk(_ el: AXUIElement, _ depth: Int, _ path: String) {
        if nodes >= maxNodes || depth > maxDepth { return }
        nodes += 1
        let role = axStr(el, "AXRole") ?? "?"
        let p = path.isEmpty ? role : path + ">" + role
        if kListRoles.contains(role) {
            out.append(ListInfo(el: el, role: role, title: axStr(el, "AXTitle") ?? "", desc: axStr(el, "AXDescription") ?? "",
                                ident: axStr(el, "AXIdentifier") ?? "", frame: axFrame(el), childCount: axChildCount(el), path: p))
            return
        }
        for c in axChildren(el) { walk(c, depth + 1, p) }
    }
    for w in axWindows(appEl) { walk(w, 0, "") }
    return out
}

func describeList(_ i: Int, _ l: ListInfo) -> String {
    return "#\(i) \(l.role) title=«\(l.title)» desc=«\(l.desc)» id=«\(l.ident)» children=\(l.childCount) \(fmtRect(l.frame))"
}

// MARK: - 截图与文字识别（用于判断发送人）

struct Bitmap {
    let width: Int
    let height: Int
    let bytes: [UInt8]   // RGBA，第 0 行是图像顶部

    init?(_ image: CGImage) {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        width = w
        height = h
        bytes = buf
    }

    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let i = (y * width + x) * 4
        return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
    }
}

struct Capture {
    let image: CGImage
    let bitmap: Bitmap
    let origin: CGPoint   // 截图左上角的屏幕坐标（点）
    let scale: CGFloat    // 像素 / 点

    /// 屏幕坐标（点）→ 截图内的像素矩形，超出部分裁掉。
    func pixelRect(_ r: CGRect) -> CGRect {
        let p = CGRect(x: (r.minX - origin.x) * scale, y: (r.minY - origin.y) * scale,
                       width: r.width * scale, height: r.height * scale).integral
        return p.intersection(CGRect(x: 0, y: 0, width: bitmap.width, height: bitmap.height))
    }

    func crop(_ r: CGRect) -> CGImage? {
        let p = pixelRect(r)
        return p.width >= 2 && p.height >= 2 ? image.cropping(to: p) : nil
    }
}

/// 截取屏幕上的一块区域（点坐标）。截图文件读入内存后立即删除，不留在磁盘上。
func captureRegion(_ rect: CGRect) -> Capture? {
    let r = rect.integral
    let path = NSTemporaryDirectory() + "wechat_ui_export_\(getpid())_\(UInt32.random(in: 0...UInt32.max)).png"
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-t", "png", "-R", "\(Int(r.minX)),\(Int(r.minY)),\(Int(r.width)),\(Int(r.height))", path]
    do { try proc.run() } catch { return nil }
    proc.waitUntilExit()
    let data = try? Data(contentsOf: URL(fileURLWithPath: path))
    try? FileManager.default.removeItem(atPath: path)
    guard proc.terminationStatus == 0, let d = data,
          let src = CGImageSourceCreateWithData(d as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
          let bmp = Bitmap(img) else { return nil }
    return Capture(image: img, bitmap: bmp, origin: r.origin, scale: CGFloat(img.width) / r.width)
}

struct OCRLine {
    let text: String
    let box: CGRect       // 相对被识别图像左上角的点坐标
    let confidence: Float
}

func recognizeText(_ image: CGImage, scale: CGFloat) -> [OCRLine] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = false
    do {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
    } catch {
        return []
    }
    let w = CGFloat(image.width) / scale
    let h = CGFloat(image.height) / scale
    let lines: [OCRLine] = (req.results ?? []).compactMap { obs in
        guard let cand = obs.topCandidates(1).first else { return nil }
        let b = obs.boundingBox
        return OCRLine(text: cand.string,
                       box: CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h),
                       confidence: cand.confidence)
    }
    return lines.sorted { abs($0.box.minY - $1.box.minY) > 4 ? $0.box.minY < $1.box.minY : $0.box.minX < $1.box.minX }
}

/// 一块像素区域里出现最多的颜色（每通道量化到 16 级），当作背景色。
func dominantColor(_ bmp: Bitmap, _ r: CGRect) -> (Int, Int, Int) {
    var counts: [Int: Int] = [:]
    let x0 = max(0, Int(r.minX)), x1 = min(bmp.width, Int(r.maxX))
    let y0 = max(0, Int(r.minY)), y1 = min(bmp.height, Int(r.maxY))
    var y = y0
    while y < y1 {
        var x = x0
        while x < x1 {
            let (cr, cg, cb) = bmp.rgb(x, y)
            counts[(cr >> 4) << 8 | (cg >> 4) << 4 | (cb >> 4), default: 0] += 1
            x += 2
        }
        y += 2
    }
    guard let best = counts.max(by: { $0.value < $1.value })?.key else { return (255, 255, 255) }
    return (((best >> 8) & 15) * 16 + 8, ((best >> 4) & 15) * 16 + 8, (best & 15) * 16 + 8)
}

// 「聊天记录」窗口里一行的版式（微信 4.2.1 实测；单位为点，相对该行左上角）：
// 左边是头像，头像右侧第一行是发送人昵称，同一行右端是日期时间，下面才是消息内容。
let kHistAvatarRect = CGRect(x: 27, y: 15, width: 28, height: 28)   // 头像内部（避开圆角边缘）
let kHistNameLeft: CGFloat = 58          // 昵称区域的左边界
let kHistNameRightInset: CGFloat = 160   // 右端留给日期时间的宽度
let kHistNameTop: CGFloat = 4
let kHistNameHeight: CGFloat = 28
let kHistHeaderHeight: CGFloat = 46      // 行顶部这么高的区域完整可见，才能识别发送人

/// 从截图里识别「聊天记录」窗口每一行的发送人昵称。
/// 昵称识别不出来时（例如昵称全是表情），退而用头像区分不同的人，记为「未识别昵称1、2…」。
final class SenderResolver {
    private var avatars: [(sig: [Int], label: String)] = []
    private(set) var ocrCalls = 0
    private(set) var avatarFallbacks = 0

    private func avatarSignature(_ cap: Capture, _ row: CGRect) -> [Int]? {
        let r = cap.pixelRect(CGRect(x: row.minX + kHistAvatarRect.minX, y: row.minY + kHistAvatarRect.minY,
                                     width: kHistAvatarRect.width, height: kHistAvatarRect.height))
        guard r.width >= 12, r.height >= 12 else { return nil }
        let n = 6
        var sig: [Int] = []
        for gy in 0..<n {
            for gx in 0..<n {
                let x0 = Int(r.minX) + Int(r.width) * gx / n, x1 = Int(r.minX) + Int(r.width) * (gx + 1) / n
                let y0 = Int(r.minY) + Int(r.height) * gy / n, y1 = Int(r.minY) + Int(r.height) * (gy + 1) / n
                var sum = (0, 0, 0)
                var count = 0
                for y in y0..<y1 {
                    for x in x0..<x1 {
                        let c = cap.bitmap.rgb(x, y)
                        sum = (sum.0 + c.0, sum.1 + c.1, sum.2 + c.2)
                        count += 1
                    }
                }
                let d = max(1, count)
                sig += [sum.0 / d, sum.1 / d, sum.2 / d]
            }
        }
        return sig
    }

    /// 返回这一行的发送人昵称。行顶部没有完整显示在列表里时返回 nil（下次再试）；
    /// 这一行没有头像也没有昵称（不是普通消息）时返回空字符串。
    func resolve(_ cap: Capture, rowFrame: CGRect, listFrame: CGRect) -> String? {
        guard rowFrame.minY >= listFrame.minY - 0.5, rowFrame.minY + kHistHeaderHeight <= listFrame.maxY + 0.5 else { return nil }
        let nameRect = CGRect(x: rowFrame.minX + kHistNameLeft, y: rowFrame.minY + kHistNameTop,
                              width: rowFrame.width - kHistNameLeft - kHistNameRightInset, height: kHistNameHeight)
        if let img = cap.crop(nameRect) {
            ocrCalls += 1
            let name = recognizeText(img, scale: cap.scale).map { $0.text }.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        guard let sig = avatarSignature(cap, rowFrame) else { return "" }
        // 头像区域几乎是纯色：这一行没有头像
        var lo = [255, 255, 255], hi = [0, 0, 0]
        for (i, v) in sig.enumerated() {
            lo[i % 3] = min(lo[i % 3], v)
            hi[i % 3] = max(hi[i % 3], v)
        }
        if (0..<3).allSatisfy({ hi[$0] - lo[$0] < 12 }) { return "" }
        avatarFallbacks += 1
        for a in avatars {
            let dist = zip(a.sig, sig).reduce(0) { $0 + abs($1.0 - $1.1) } / sig.count
            if dist < 10 { return a.label }
        }
        let label = "未识别昵称\(avatars.count + 1)"
        avatars.append((sig, label))
        return label
    }
}

/// 截一张列表区域的图，并保证截图和行坐标对应同一时刻：截图前后各读一次行，位置没变才算数。
/// 返回截图和按屏幕顺序排列的行。列表一直在动（滚动动画没停）时返回 nil。
func stableCapture(_ list: AXUIElement, listFrame: CGRect) -> (cap: Capture, rows: [Row])? {
    for _ in 0..<6 {
        let a = readRows(list)
        guard let cap = captureRegion(listFrame) else { return nil }
        let b = readRows(list)
        if a.count == b.count, zip(a, b).allSatisfy({ $0.text == $1.text && abs($0.frame!.minY - $1.frame!.minY) < 0.5 }) {
            return (cap, b)
        }
        usleep(120_000)
    }
    return nil
}

/// 自己的昵称：主窗口左侧栏最上面那个头像按钮的标题。找不到时返回 nil。
func detectOwnNickname(_ appEl: AXUIElement) -> String? {
    var best: (y: CGFloat, name: String)?
    var nodes = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
        if nodes > 400 || depth > 3 { return }
        nodes += 1
        let v = axMulti(el, ["AXRole", "AXTitle", "AXPosition", "AXSize"])
        let role = (v[0] as? String) ?? ""
        if role == "AXButton", let title = v[1] as? String, !title.isEmpty, let f = rectFrom(v[2], v[3]),
           f.minX < 40, f.width >= 28, f.width <= 48, abs(f.width - f.height) <= 2, axChildCount(el) == 0 {
            if best == nil || f.minY < best!.y { best = (f.minY, title) }
        }
        if kListRoles.contains(role) { return }
        for c in axChildren(el) { walk(c, depth + 1) }
    }
    for w in axWindows(appEl) where axStr(w, "AXSubrole") == "AXStandardWindow" { walk(w, 0) }
    return best?.name
}

/// probe --visual：截一张「聊天记录」窗口的图，输出每行里文字块的位置（文字脱敏）和左侧区域的形状，
/// 用来确定头像、昵称在一行里的位置。不输出聊天内容。
func runVisualProbe(_ app: NSRunningApplication, _ appEl: AXUIElement) -> Int32 {
    guard CGPreflightScreenCaptureAccess() else {
        print("✗ 没有「屏幕录制」权限。")
        return 2
    }
    bringToFront(app, appEl)
    usleep(500_000)
    guard let info = openHistoryList(appEl) else {
        print("✗ 没能打开「聊天记录」窗口。")
        return 1
    }
    if let w = axCopy(info.el, "AXWindow"), CFGetTypeID(w) == AXUIElementGetTypeID() {
        AXUIElementPerformAction(w as! AXUIElement, "AXRaise" as CFString)
        usleep(500_000)
    }
    guard let lf = axFrame(info.el), let cap = captureRegion(lf) else {
        print("✗ 截图失败。")
        return 1
    }
    let rows = readRows(info.el)
    print("列表 \(fmtRect(lf))，截图 \(cap.bitmap.width)×\(cap.bitmap.height) 像素，缩放 \(cap.scale)，可见行 \(rows.count)")
    print("自己的昵称（左侧栏头像按钮）：" + (detectOwnNickname(appEl).map { shown($0, private: true) } ?? "未找到"))
    let resolver = SenderResolver()
    for (i, row) in rows.enumerated() {
        guard let f = row.frame else { continue }
        let vis = f.intersection(lf)
        let pr = cap.pixelRect(vis)
        let bg = dominantColor(cap.bitmap, pr)
        print("[\(i)] 行 \(fmtRect(f)) 完整可见=\(lf.contains(f)) 背景色=\(bg) 文本=" + shown(row.text, private: true))
        let t0 = Date()
        let who = resolver.resolve(cap, rowFrame: f, listFrame: lf)
        print("      发送人识别：" + (who.map { $0.isEmpty ? "（无头像无昵称）" : shown($0, private: true) } ?? "（行顶部不完整，跳过）")
              + String(format: "，耗时 %.0f 毫秒", Date().timeIntervalSince(t0) * 1000))
        if let img = cap.crop(vis) {
            for line in recognizeText(img, scale: cap.scale) {
                let b = line.box
                print("      文字块 x=\(Int(b.minX)) y=\(Int(b.minY)) w=\(Int(b.width)) h=\(Int(b.height)) 置信度=\(String(format: "%.2f", line.confidence)) " + shown(line.text, private: true))
            }
        }
        if i < 2 {
            // 左侧 96 点宽的区域，每个字符代表 3×3 点：# 表示大部分像素不是背景色
            let cell = 3.0 * cap.scale
            var yy = pr.minY
            while yy + cell <= pr.maxY {
                var lineStr = "      "
                var xx = pr.minX
                while xx + cell <= pr.minX + 96 * cap.scale {
                    var non = 0
                    var total = 0
                    for py in Int(yy)..<Int(yy + cell) {
                        for px in Int(xx)..<Int(xx + cell) {
                            let (cr, cg, cb) = cap.bitmap.rgb(px, py)
                            total += 1
                            if abs(cr - bg.0) + abs(cg - bg.1) + abs(cb - bg.2) > 40 { non += 1 }
                        }
                    }
                    lineStr += non * 2 > total ? "#" : (non * 10 > total ? "+" : ".")
                    xx += cell
                }
                print(lineStr)
                yy += cell
            }
        }
    }
    return 0
}

// MARK: - 截图识别模式（微信不向辅助功能接口暴露界面时的后备方案）
//
// 思路：把「聊天记录」窗口的列表当成一张很长的纵向图。每滚动一步截一张图，用逐行像素签名
// 算出这一步实际滚了多少像素（配准），于是每张图里的文字和图块都能换算成「长图坐标」；
// 每张图只取上一张图还没覆盖到的那一段，所以同一行文字只识别一次，不需要按文本去重
// （文字识别的结果两次未必一样，按文本去重不可靠）。最后按每条消息左侧的头像把长图切成一条条消息。

struct ScreenWindow {
    let id: Int
    let rect: CGRect      // 屏幕坐标（点）
    let title: String
}

/// 在屏幕上找微信的「聊天记录」窗口。只看系统的窗口列表，不依赖辅助功能树。
func findHistoryWindowOnScreen(pid: pid_t) -> ScreenWindow? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
        let name = (w[kCGWindowName as String] as? String) ?? ""
        guard name.contains("聊天记录") || name.lowercased().contains("chat history"),
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              let id = w[kCGWindowNumber as String] as? Int, r.width > 200, r.height > 300 else { continue }
        return ScreenWindow(id: id, rect: r, title: name)
    }
    return nil
}

/// 屏幕上某一点最上面的普通窗口的编号（用来确认滚轮事件会落到目标窗口上）。
func topWindowID(at p: CGPoint) -> Int? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        guard (w[kCGWindowLayer as String] as? Int) == 0, ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.01,
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p) else { continue }
        return w[kCGWindowNumber as String] as? Int
    }
    return nil
}

/// 截取一个窗口本身的画面（不含阴影；被别的窗口挡住一部分也能截到）。截图读入内存后立即删除。
func captureWindow(_ w: ScreenWindow) -> Capture? {
    let path = NSTemporaryDirectory() + "wechat_ui_export_\(getpid())_\(UInt32.random(in: 0...UInt32.max)).png"
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-t", "png", "-l", "\(w.id)", path]
    do { try proc.run() } catch { return nil }
    proc.waitUntilExit()
    let data = try? Data(contentsOf: URL(fileURLWithPath: path))
    try? FileManager.default.removeItem(atPath: path)
    guard proc.terminationStatus == 0, let d = data,
          let src = CGImageSourceCreateWithData(d as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
          let bmp = Bitmap(img) else { return nil }
    return Capture(image: img, bitmap: bmp, origin: w.rect.origin, scale: CGFloat(img.width) / w.rect.width)
}

// 「聊天记录」窗口的版面（微信 4.2.1 实测；单位为点，相对窗口左上角）
let kOcrListTop: CGFloat = 137         // 标题栏 + 搜索框 + 分类标签的总高度，下面才是消息列表
let kOcrAvatarLeft: CGFloat = 20       // 头像所在的竖条
let kOcrAvatarRight: CGFloat = 60
let kOcrContentLeft: CGFloat = 62      // 昵称和正文从这里开始
let kOcrRightInset: CGFloat = 16       // 右边缘留给滚动条，不参与比对
let kOcrDateWidth: CGFloat = 175       // 行首右端日期时间所占的宽度
let kOcrWrapMargin: CGFloat = 117      // 正文折行处到窗口右边缘的距离
let kOcrHeadHeight: CGFloat = 19       // 头像顶部往下这么高是「昵称 + 日期」那一行
let kOcrCardWidth: CGFloat = 248       // 链接 / 文件 / 转发等卡片的固定宽度
/// 与背景色相差超过这个值（三通道绝对差之和）就算有内容。取得很小，是为了把白底图片（255）和列表背景（250）分开。
let kOcrInkThreshold = 8

/// 列表区域里出现最多的颜色（精确值），当作背景色。
func exactBackground(_ bmp: Bitmap, top: Int) -> (Int, Int, Int) {
    var counts: [Int: Int] = [:]
    var y = top
    while y < bmp.height {
        var x = 0
        while x < bmp.width {
            let c = bmp.rgb(x, y)
            counts[c.0 << 16 | c.1 << 8 | c.2, default: 0] += 1
            x += 5
        }
        y += 5
    }
    guard let best = counts.max(by: { $0.value < $1.value })?.key else { return (255, 255, 255) }
    return ((best >> 16) & 255, (best >> 8) & 255, best & 255)
}

/// 一帧列表区域的逐像素行扫描结果。
struct FrameScan {
    let height: Int        // 列表区域的像素行数
    let sig: [UInt64]      // 每个像素行的内容签名
    let blank: [Bool]      // 该像素行是否全是背景
    let avatar: [Bool]     // 该像素行在头像竖条里是否有内容
    var volatile: [Bool]   // 该像素行的内容一直在变（动图、正在加载的图片），比对时跳过
}

/// 扫描位图里从 top 像素行开始的列表区域。x0..<x1 是参与比对的列范围（避开滚动条）。
func scanFrame(_ bmp: Bitmap, top: Int, x0: Int, x1: Int, avatarX: Range<Int>, bg: (Int, Int, Int)) -> FrameScan {
    let h = max(0, bmp.height - top)
    var sig = [UInt64](repeating: 0, count: h)
    var blank = [Bool](repeating: true, count: h)
    var avatar = [Bool](repeating: false, count: h)
    let w = bmp.width
    bmp.bytes.withUnsafeBufferPointer { p in
        for y in 0..<h {
            var hsh: UInt64 = 1469598103934665603
            var isBlank = true
            var av = false
            let base = (top + y) * w * 4
            var x = x0
            while x < x1 {
                let i = base + x * 4
                let r = Int(p[i]), g = Int(p[i + 1]), b = Int(p[i + 2])
                hsh = (hsh ^ UInt64((r >> 2) << 12 | (g >> 2) << 6 | (b >> 2))) &* 1099511628211
                if abs(r - bg.0) + abs(g - bg.1) + abs(b - bg.2) > kOcrInkThreshold {
                    isBlank = false
                    if avatarX.contains(x) { av = true }
                }
                x += 1
            }
            sig[y] = hsh
            blank[y] = isBlank
            avatar[y] = av
        }
    }
    return FrameScan(height: h, sig: sig, blank: blank, avatar: avatar, volatile: [Bool](repeating: false, count: h))
}

let kOcrMaxGrabTries = 40      // 画面一直大面积在变时，最多截多少张来等它稳定（约 8 秒）

/// 截图还没稳定时要不要接着等。tries 是已经截了几张，changed 是最近两次比较里有变化的像素行数。
/// 只是局部在变（动图）就不等了，那些行标成「一直在变」、比对时跳过；
/// 一半以上的行都在变（图片正在加载、版面在调整、列表还没停稳），就接着等。
func keepWaitingForStableFrame(tries: Int, changed: Int, height: Int) -> Bool {
    if tries < 6 { return true }
    if tries >= kOcrMaxGrabTries { return false }
    return changed * 2 >= height
}

struct ShiftMatch: Equatable {
    let shift: Int         // cur 的第 y 行对应 prev 的第 y + shift 行（往更早的方向滚动时为正）
    let ratio: Double      // 重叠区域里有内容的像素行中，签名一致的比例
    let informative: Int   // 重叠区域里有内容的像素行数
}

/// 帧间配准：算出后一帧相对前一帧滚动了多少像素行。对不上时返回 nil。
/// 内容有周期性（连着几条一模一样的消息）时会有多个位移都对得上，取离 expected 最近的那个。
func registerShift(prev: FrameScan, cur: FrameScan, expected: Int?) -> ShiftMatch? {
    let h = min(prev.height, cur.height)
    guard h > 60 else { return nil }
    // 两帧完全一样：没有滚动。
    // 要比过足够多的像素行才算数：整幅画面都在变（图片正在加载、版面在调整、列表还没停稳）时每一行都被标成「一直在变」，
    // 一行都没比，不能当成「没有滚动」（否则连着几步都这样就会被误判成已经到头）
    var same = true
    var infoAll = 0, compared = 0
    for y in 0..<h where !cur.volatile[y] && !prev.volatile[y] {
        compared += 1
        if cur.sig[y] != prev.sig[y] { same = false; break }
        if !cur.blank[y] { infoAll += 1 }
    }
    if same && compared >= max(24, h / 4) { return ShiftMatch(shift: 0, ratio: 1, informative: infoAll) }

    var cands: [ShiftMatch] = []
    for s in -(h - 20)...(h - 20) {
        let y0 = max(0, -s), y1 = min(h, h - s)
        var info = 0, hit = 0
        var y = y0
        while y < y1 {
            let py = y + s
            if !(cur.blank[y] && prev.blank[py]) && !cur.volatile[y] && !prev.volatile[py] {
                info += 1
                if cur.sig[y] == prev.sig[py] { hit += 1 }
            }
            y += 1
        }
        if info >= 24 { cands.append(ShiftMatch(shift: s, ratio: Double(hit) / Double(info), informative: info)) }
    }
    guard let best = cands.map({ $0.ratio }).max() else { return nil }
    if best >= 0.6 {
        let good = cands.filter { $0.ratio >= best - 0.04 }
        if let e = expected {
            return good.min { a, b in
                let da = abs(a.shift - e), db = abs(b.shift - e)
                return da != db ? da < db : a.ratio > b.ratio
            }
        }
        return good.max { a, b in a.ratio != b.ratio ? a.ratio < b.ratio : a.informative < b.informative }
    }
    // 画面里有没被认出来的动态内容时吻合度会偏低：只接受预期位移附近、且是全局最好的那个
    if let e = expected {
        let near = cands.filter { abs($0.shift - e) <= 40 && $0.ratio >= 0.3 && Double($0.informative) * $0.ratio >= 40 }
        if let n = near.max(by: { $0.ratio < $1.ratio }), n.ratio >= best - 0.04 { return n }
    }
    return nil
}

/// 布尔数组里连续为 true 的区段（允许中间有不超过 maxGap 的空隙）。
func runs(_ flags: [Bool], from: Int, to: Int, maxGap: Int) -> [Range<Int>] {
    var out: [Range<Int>] = []
    var start = -1
    var last = -1
    var y = max(0, from)
    let end = min(flags.count, to)
    while y < end {
        if flags[y] {
            if start < 0 {
                start = y
            } else if y - last > maxGap + 1 {
                out.append(start..<(last + 1))
                start = y
            }
            last = y
        }
        y += 1
    }
    if start >= 0 { out.append(start..<(last + 1)) }
    return out
}

/// 一块非背景的内容（缩略图、卡片、表情，或者没被文字识别认出来的字），坐标为点。
struct InkBlob: Equatable {
    var rect: CGRect
    var fill: Double            // 外接矩形里有内容的格子占比
    var colorful: Double        // 有内容的格子里，明显带颜色（不是灰阶）的占比
    var animated = false        // 画面一直在变（动画表情）
    var isGraphic: Bool { return rect.height >= 24 }
}

/// 在像素行 [y0, y1)、像素列 [x0, x1) 里找非背景的连通块（y 相对列表区域顶部）。
func findBlobs(_ bmp: Bitmap, top: Int, y0: Int, y1: Int, x0: Int, x1: Int, bg: (Int, Int, Int), scale: CGFloat) -> [InkBlob] {
    let cell = max(2, Int(2 * scale))
    let gw = max(0, (x1 - x0) / cell), gh = max(0, (y1 - y0) / cell)
    guard gw > 0, gh > 0 else { return [] }
    var ink = [UInt8](repeating: 0, count: gw * gh)      // 0 无内容，1 灰阶内容，2 彩色内容
    let w = bmp.width
    bmp.bytes.withUnsafeBufferPointer { p in
        for gy in 0..<gh {
            for gx in 0..<gw {
                var any = false
                var color = false
                for dy in 0..<cell {
                    let base = (top + y0 + gy * cell + dy) * w * 4
                    for dx in 0..<cell {
                        let i = base + (x0 + gx * cell + dx) * 4
                        let r = Int(p[i]), g = Int(p[i + 1]), b = Int(p[i + 2])
                        if abs(r - bg.0) + abs(g - bg.1) + abs(b - bg.2) > kOcrInkThreshold {
                            any = true
                            if max(r, g, b) - min(r, g, b) > 40 { color = true }
                        }
                    }
                }
                ink[gy * gw + gx] = any ? (color ? 2 : 1) : 0
            }
        }
    }
    var seen = [Bool](repeating: false, count: gw * gh)
    var out: [InkBlob] = []
    var stack: [Int] = []
    // 8 邻域，并允许横向隔一格相连（同一行文字的相邻字之间有空隙）
    let neighbors = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (-1, 1), (1, -1), (-1, -1), (2, 0), (-2, 0)]
    let unit = CGFloat(cell) / scale
    for start in 0..<(gw * gh) where ink[start] != 0 && !seen[start] {
        stack.removeAll(keepingCapacity: true)
        stack.append(start)
        seen[start] = true
        var minX = gw, maxX = 0, minY = gh, maxY = 0, n = 0, nc = 0
        while let i = stack.popLast() {
            let x = i % gw, y = i / gw
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            n += 1
            if ink[i] == 2 { nc += 1 }
            for (dx, dy) in neighbors {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, ny >= 0, nx < gw, ny < gh else { continue }
                let j = ny * gw + nx
                if ink[j] != 0 && !seen[j] {
                    seen[j] = true
                    stack.append(j)
                }
            }
        }
        let rect = CGRect(x: CGFloat(x0) / scale + CGFloat(minX) * unit, y: CGFloat(y0) / scale + CGFloat(minY) * unit,
                          width: CGFloat(maxX - minX + 1) * unit, height: CGFloat(maxY - minY + 1) * unit)
        let area = (maxX - minX + 1) * (maxY - minY + 1)
        out.append(InkBlob(rect: rect, fill: Double(n) / Double(area), colorful: Double(nc) / Double(n)))
    }
    return out
}

/// 一块像素区域缩成 n×n 后每格的平均颜色。
func gridSignature(_ bmp: Bitmap, x0: Int, x1: Int, y0: Int, y1: Int, n: Int = 6) -> [Int] {
    var sig: [Int] = []
    guard x1 - x0 >= n, y1 - y0 >= n else { return sig }
    for gy in 0..<n {
        for gx in 0..<n {
            let xa = x0 + (x1 - x0) * gx / n, xb = x0 + (x1 - x0) * (gx + 1) / n
            let ya = y0 + (y1 - y0) * gy / n, yb = y0 + (y1 - y0) * (gy + 1) / n
            var sum = (0, 0, 0)
            var count = 0
            for y in ya..<yb {
                for x in xa..<xb {
                    let c = bmp.rgb(x, y)
                    sum = (sum.0 + c.0, sum.1 + c.1, sum.2 + c.2)
                    count += 1
                }
            }
            let d = max(1, count)
            sig += [sum.0 / d, sum.1 / d, sum.2 / d]
        }
    }
    return sig
}

/// 把一小块图像放大后单独识别（很短的文字、单个字符夹在整幅图里容易被漏掉）。
func recognizeEnlarged(_ image: CGImage, scale: CGFloat, bg: (Int, Int, Int), factor: Int = 3, margin: Int = 60) -> [OCRLine] {
    let w = image.width * factor + margin * 2, h = image.height * factor + margin * 2
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
    ctx.setFillColor(red: CGFloat(bg.0) / 255, green: CGFloat(bg.1) / 255, blue: CGFloat(bg.2) / 255, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: margin, y: margin, width: image.width * factor, height: image.height * factor))
    guard let big = ctx.makeImage() else { return [] }
    return recognizeText(big, scale: scale * CGFloat(factor))
}

/// 长图坐标里的一行文字（y 为点，从采集起点算起）。
struct DocLine: Equatable {
    var text: String
    var x0: CGFloat
    var x1: CGFloat
    var y0: CGFloat
    var y1: CGFloat
    var conf: Float
    var midY: CGFloat { return (y0 + y1) / 2 }
    var height: CGFloat { return y1 - y0 }
}

/// 长图坐标里的一个头像（每条消息一个）。
struct DocAvatar: Equatable {
    var y0: CGFloat
    var y1: CGFloat
    var sig: [Int]      // 头像缩成 6×6 后的颜色，用来在昵称识别不出时区分不同的人
}

/// 把一帧帧截图拼成长图坐标下的文字、头像和图块。
final class OcrCollector {
    let scale: CGFloat
    let width: CGFloat           // 窗口宽度（点）
    var docTopPx = 0             // 当前帧的列表顶部在长图里的像素行
    var committedPx = 0          // 长图里已经取走内容的下边界（像素行）
    // 下面四个数组只留还没写出的部分：已经确定的消息由 takeSettled 取走后，对应的内容就从这里删掉
    var lines: [DocLine] = []
    var avatars: [DocAvatar] = []
    var blobs: [InkBlob] = []    // 图形，以及没被文字识别解释掉的零散内容
    var gapsAt: [CGFloat] = []   // 没能接上的位置（长图坐标，点）
    var avatarTotal = 0          // 累计检测到的头像数（约等于消息数）
    var gapTotal = 0             // 累计缺口数
    var frameHeightPt: CGFloat = 0                    // 列表区域的高度（点），takeSettled 按它留余量
    private(set) var flushedTop = -CGFloat.infinity   // 已取走的消息的下边界，即下一条还没取走的消息的开头
    var lastCutLocal = 0         // 最近一帧里取到的下边界（帧内像素行）
    var ocrMillis = 0
    var rescued = 0              // 整幅识别漏掉、放大后补识别出来的文字块数
    var recognize = true         // 自测时关掉文字识别
    var recognizer: ((CGImage, CGFloat) -> [OCRLine])?   // 自测时用它代替系统文字识别
    var onNewLine: ((DocLine) -> Void)?               // 每新增一行文字调用一次
    private(set) var recentLines: [DocLine] = []      // 最近采到的文字行（长图坐标）；画面接不上时靠它们按文字重新对位
    // --verify-stream：另外留一份全量数据，结束时用一次性处理的做法再算一遍，和边采边写的结果对比
    var keepAll = false
    var allLines: [DocLine] = []
    var allAvatars: [DocAvatar] = []
    var allBlobs: [InkBlob] = []
    var allGaps: [CGFloat] = []

    init(scale: CGFloat, width: CGFloat) {
        self.scale = scale
        self.width = width
    }

    private func addLine(_ l: DocLine) {
        lines.append(l)
        recentLines.append(l)
        if recentLines.count > 200 { recentLines.removeFirst(recentLines.count - 150) }
        if keepAll { allLines.append(l) }
        onNewLine?(l)
    }

    /// 识别一帧列表区域里的全部文字行（帧内坐标，点）。只读，不改采集状态。
    func readFrame(_ cap: Capture, _ scan: FrameScan) -> [OCRLine] {
        let h = scan.height
        let top = cap.bitmap.height - h
        guard recognize, let crop = cap.image.cropping(to: CGRect(x: 0, y: top, width: cap.bitmap.width, height: h)) else { return [] }
        let t0 = Date()
        let out = recognizer.map { $0(crop, scale) } ?? recognizeText(crop, scale: scale)
        ocrMillis += Int(Date().timeIntervalSince(t0) * 1000)
        return out
    }

    private func addAvatar(_ a: DocAvatar) {
        avatars.append(a)
        avatarTotal += 1
        if keepAll { allAvatars.append(a) }
    }

    private func addBlob(_ b: InkBlob) {
        blobs.append(b)
        if keepAll { allBlobs.append(b) }
    }

    private func addGap(_ y: CGFloat) {
        gapsAt.append(y)
        gapTotal += 1
        if keepAll { allGaps.append(y) }
    }

    /// 取出已经确定的消息（新→旧），并把它们占用的文字行、头像、图块从内存里丢掉。
    ///
    /// 平时（all 为 false）：一条消息要等「下一条的开头已经落在采集前沿上方半屏以外」才算确定，最后一条永远留着。
    /// 之后新来的内容都在采集前沿附近，够不着这些消息，所以分批取走和最后一次性切分的结果完全一样。
    /// 结束时（all 为 true）：全部取出；dropLast 为 true 时丢掉最后一条（没采到头，它可能还没露全）。
    func takeSettled(all: Bool, dropLast: Bool = false) -> [OcrRow] {
        let docEnd = CGFloat(committedPx) / scale
        var rows = splitRows(lines: lines, avatars: avatars, blobs: blobs, gapsAt: gapsAt, width: width, docEnd: docEnd)
        // 头像比文字行多留半屏（保守做法：一行日期的中心可能比它的顶部低很多，判断它旁边有没有头像时头像得还在）。
        // 多留的头像会切出几条已经取走过的消息，去掉
        rows.removeAll { $0.top < flushedTop }
        if all {
            if dropLast, !rows.isEmpty { rows.removeLast() }
            lines.removeAll()
            avatars.removeAll()
            blobs.removeAll()
            gapsAt.removeAll()
            flushedTop = .infinity
            return rows
        }
        let margin = frameHeightPt / 2 + 24
        var k = 0
        if rows.count > 1 {
            // 两个开头的位置完全相同时不能从中间切开，否则前一个会被取走两次
            for i in 1..<rows.count where rows[i].top <= docEnd - margin && rows[i].top > rows[i - 1].top { k = i }
        }
        guard k > 0 else { return [] }
        let boundary = rows[k].top
        let lastTaken = rows[k - 1].top
        lines.removeAll { $0.midY < boundary - 4 }
        blobs.removeAll { $0.rect.midY < boundary - 4 }
        avatars.removeAll { $0.y0 < boundary - margin }
        gapsAt.removeAll { $0 <= lastTaken + 1 }
        flushedTop = boundary
        return Array(rows[0..<k])
    }

    /// 接不上时从当前画面重新开始：跳过画面顶部不完整的那条消息，从第一个完整的头像开始取。
    func restartAfterGap(_ scan: FrameScan) {
        addGap(CGFloat(committedPx) / scale)
        let first = runs(scan.avatar, from: 0, to: scan.height, maxGap: Int(4 * scale)).first { $0.lowerBound > Int(2 * scale) }
        let from = max(0, (first?.lowerBound ?? 0) - Int(6 * scale))
        docTopPx = committedPx - from
    }

    /// 取走这一帧里还没取过的那一段。final 为 true 时一直取到帧底（已经滚到头了）。
    func ingest(_ cap: Capture, _ scan: FrameScan, bg: (Int, Int, Int), final: Bool) {
        let h = scan.height
        frameHeightPt = CGFloat(h) / scale
        var from = committedPx - docTopPx
        if from < 0 {
            // 上一帧取到的位置已经滚出了画面：中间有一段没采到
            addGap(CGFloat(committedPx) / scale)
            committedPx = docTopPx
            from = 0
        }
        var cut = h
        if !final {
            cut = -1
            var run = 0
            var y = h - 1
            while y > from {
                if scan.blank[y] {
                    run += 1
                    if run >= 3 { cut = y + 1; break }
                } else {
                    run = 0
                }
                y -= 1
            }
            if cut < 0 {
                // 从上次取到的位置到帧底没有一条空白带（一张很高的图占满了画面）
                if from > h / 3 { lastCutLocal = from; return }
                cut = h   // 再不取就要滚出画面了，只好硬切在帧底
            }
        }
        lastCutLocal = cut
        guard cut > from else { return }
        let top = cap.bitmap.height - h
        let topPt = CGFloat(docTopPx) / scale
        let fromPt = CGFloat(from) / scale, cutPt = CGFloat(cut) / scale

        // 文字：识别整个列表区域，只留中心落在本段里的行
        let frameLines = readFrame(cap, scan)
        for l in frameLines where l.box.midY > fromPt && l.box.midY <= cutPt {
            addLine(DocLine(text: l.text, x0: l.box.minX, x1: l.box.maxX, y0: l.box.minY + topPt, y1: l.box.maxY + topPt, conf: l.confidence))
        }

        // 头像
        let ax0 = Int(kOcrAvatarLeft * scale), ax1 = Int(kOcrAvatarRight * scale)
        for r in runs(scan.avatar, from: from, to: cut, maxGap: Int(4 * scale)) {
            let hPt = CGFloat(r.count) / scale
            guard hPt >= 22, hPt <= 46 else { continue }
            addAvatar(DocAvatar(y0: CGFloat(r.lowerBound) / scale + topPt, y1: CGFloat(r.upperBound) / scale + topPt,
                                sig: gridSignature(cap.bitmap, x0: ax0, x1: ax1, y0: top + r.lowerBound, y1: top + r.upperBound)))
        }

        // 正文区域里的图块
        let found = findBlobs(cap.bitmap, top: top, y0: from, y1: cut, x0: Int(kOcrContentLeft * scale),
                              x1: cap.bitmap.width - Int(kOcrRightInset * scale), bg: bg, scale: scale)
        let graphics = found.filter { $0.isGraphic }
        for var b in graphics {
            let ya = max(0, Int(b.rect.minY * scale)), yb = min(h, Int(b.rect.maxY * scale))
            if yb > ya {
                var moving = 0
                for y in ya..<yb where scan.volatile[y] { moving += 1 }
                b.animated = moving * 4 >= (yb - ya)
            }
            b.rect.origin.y += topPt
            addBlob(b)
        }
        // 零散的小块：被识别出的文字盖住的不管；剩下的，彩色的当作表情符号，灰阶的放大后再识别一次
        var loose: [InkBlob] = []
        for b in found where !b.isGraphic && b.rect.height >= 3 && b.rect.width >= 2 {
            let c = CGPoint(x: b.rect.midX, y: b.rect.midY)
            if graphics.contains(where: { $0.rect.insetBy(dx: -2, dy: -2).contains(c) }) { continue }
            if frameLines.contains(where: { $0.box.insetBy(dx: -5, dy: -4).contains(c) }) { continue }
            loose.append(b)
        }
        loose.sort { abs($0.rect.midY - $1.rect.midY) > 6 ? $0.rect.midY < $1.rect.midY : $0.rect.minX < $1.rect.minX }
        var groups: [[InkBlob]] = []
        for b in loose {
            if let last = groups.last?.last, abs(last.rect.midY - b.rect.midY) <= 8, b.rect.minX - last.rect.maxX <= 30 {
                groups[groups.count - 1].append(b)
            } else {
                groups.append([b])
            }
        }
        for g in groups {
            var box = g[0].rect
            for b in g.dropFirst() { box = box.union(b.rect) }
            let colorful = g.map { $0.colorful }.max() ?? 0
            var text = ""
            var conf: Float = 0
            if recognize && recognizer == nil && colorful < 0.3 {
                let pad = box.insetBy(dx: -6, dy: -3)
                let px = CGRect(x: pad.minX * scale, y: CGFloat(top) + pad.minY * scale, width: pad.width * scale, height: pad.height * scale).integral
                if let crop = cap.image.cropping(to: px) {
                    let got = recognizeEnlarged(crop, scale: scale, bg: bg)
                    text = got.map { $0.text }.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                    conf = got.map { $0.confidence }.min() ?? 0
                }
            }
            if !text.isEmpty {
                rescued += 1
                addLine(DocLine(text: text, x0: box.minX, x1: box.maxX, y0: box.minY + topPt, y1: box.maxY + topPt, conf: conf))
            } else {
                var b = InkBlob(rect: box, fill: 1, colorful: colorful)
                b.rect.origin.y += topPt
                addBlob(b)
            }
        }
        committedPx = docTopPx + cut
    }
}

let kOcrDatePattern = #"(\d{4})\s*年\s*(\d{1,2})\s*月\s*(\d{1,2})\s*日\s*(\d{1,2})\s*[:：.]\s*(\d{2})"#

/// 解析行首的「2026年12月9日 20:56」（文字识别可能丢掉空格、把冒号认成别的符号）。
func parseOcrDate(_ s: String, calendar cal: Calendar) -> Date? {
    guard let m = regexFirst(kOcrDatePattern, s) else { return nil }
    let v = m.groups.dropFirst().map { Int($0) ?? -1 }
    guard v.count == 5, v[0] >= 2010, v[0] <= 2100, (1...12).contains(v[1]), (1...31).contains(v[2]),
          (0...23).contains(v[3]), (0...59).contains(v[4]) else { return nil }
    var c = DateComponents()
    c.year = v[0]
    c.month = v[1]
    c.day = v[2]
    c.hour = v[3]
    c.minute = v[4]
    return cal.date(from: c)
}

/// 长图里切出来的一条消息。
struct OcrRow: Equatable {
    var top: CGFloat                 // 头像顶部（长图坐标，点）
    var bottom: CGFloat              // 下一条消息的头像顶部
    var avatarSig: [Int] = []
    var nameLines: [DocLine] = []
    var dateLine: DocLine?
    var lines: [DocLine] = []        // 行首以下的文字
    var blobs: [InkBlob] = []        // 行首以下的图块
    var gapBefore = false            // 这条消息上方（更新的方向）有一段没采到
}

/// 按头像把长图切成一条条消息（从上到下，即新→旧）。
func splitRows(lines: [DocLine], avatars: [DocAvatar], blobs: [InkBlob], gapsAt: [CGFloat] = [], width: CGFloat, docEnd: CGFloat) -> [OcrRow] {
    let dateLeft = width - kOcrDateWidth
    func isDate(_ l: DocLine) -> Bool { return l.x0 >= dateLeft && regexFirst(kOcrDatePattern, l.text) != nil }
    var starts: [(y: CGFloat, sig: [Int])] = avatars.sorted { $0.y0 < $1.y0 }.map { (y: $0.y0, sig: $0.sig) }
    // 头像没检测到（比如头像几乎是纯背景色）但行首的日期在：也算一条消息的开头
    let avatarYs = starts.map { $0.y }
    var extra: [(y: CGFloat, sig: [Int])] = []
    for l in lines where isDate(l) {
        let y = l.y0 - 4
        var lo = 0, hi = avatarYs.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if avatarYs[mid] < y { lo = mid + 1 } else { hi = mid }
        }
        let near = [lo - 1, lo].contains { $0 >= 0 && $0 < avatarYs.count && abs(avatarYs[$0] - y) <= 14 }
        if !near { extra.append((y: y, sig: [])) }
    }
    if !extra.isEmpty {
        starts += extra
        starts.sort { $0.y < $1.y }
    }
    let sortedLines = lines.sorted { $0.midY < $1.midY }
    let sortedBlobs = blobs.sorted { $0.rect.midY < $1.rect.midY }
    let sortedGaps = gapsAt.sorted()
    var li = 0, bi = 0, gi = 0
    var rows: [OcrRow] = []
    for (i, s) in starts.enumerated() {
        let bottom = i + 1 < starts.count ? starts[i + 1].y : docEnd
        var row = OcrRow(top: s.y, bottom: bottom, avatarSig: s.sig)
        while gi < sortedGaps.count && sortedGaps[gi] <= s.y + 1 {
            row.gapBefore = true
            gi += 1
        }
        let lower = s.y - 4, upper = bottom - 4
        let headBottom = s.y + kOcrHeadHeight
        while li < sortedLines.count && sortedLines[li].midY < lower { li += 1 }
        while li < sortedLines.count && sortedLines[li].midY < upper {
            let l = sortedLines[li]
            if l.midY < headBottom {
                if isDate(l) { row.dateLine = l } else { row.nameLines.append(l) }
            } else {
                row.lines.append(l)
            }
            li += 1
        }
        while bi < sortedBlobs.count && sortedBlobs[bi].rect.midY < lower { bi += 1 }
        while bi < sortedBlobs.count && sortedBlobs[bi].rect.midY < upper {
            if sortedBlobs[bi].rect.midY >= headBottom { row.blobs.append(sortedBlobs[bi]) }
            bi += 1
        }
        rows.append(row)
    }
    return rows
}

/// 把正文的若干行拼成一段文字。行尾接近折行边界的认为是自动折行，直接接上；否则保留换行。
func joinWrappedLines(_ ls: [DocLine], wrapEdge: CGFloat) -> String {
    // 先把同一视觉行上被拆开的片段合并
    var visual: [(text: String, x1: CGFloat, midY: CGFloat)] = []
    let sorted = ls.sorted { abs($0.midY - $1.midY) > 6 ? $0.midY < $1.midY : $0.x0 < $1.x0 }
    for l in sorted {
        let t = l.text.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { continue }
        if let last = visual.last, abs(last.midY - l.midY) <= 6 {
            visual[visual.count - 1].text += " " + t
            visual[visual.count - 1].x1 = max(last.x1, l.x1)
        } else {
            visual.append((text: t, x1: l.x1, midY: l.midY))
        }
    }
    var out = ""
    for (i, v) in visual.enumerated() {
        if i > 0 {
            if visual[i - 1].x1 >= wrapEdge - 45 {
                if let a = out.last, let b = v.text.first, a.isASCII, b.isASCII,
                   a.isLetter || a.isNumber, b.isLetter || b.isNumber {
                    out += " "
                }
            } else {
                out += "\n"
            }
        }
        out += v.text
    }
    return out
}

/// 一条消息整理后的结果。
struct ComposedRow {
    var name: String           // 识别出的发送人昵称
    var date: Date?
    var content: String
    var conf: Float            // 用到的文字里最低的识别置信度（没有文字时为 1）
    var avatarSig: [Int]
    var gapBefore: Bool
    var unread: Bool           // 有内容没能识别出来
}

/// 卡片（链接、文件、转发的聊天记录等）按里面的文字猜类型，返回方括号里的标签。
func cardLabel(_ texts: [String]) -> String {
    let all = texts.joined(separator: "\n")
    let footer = texts.last ?? ""
    if footer.contains("聊天记录") || regexFirst("的聊天记录$", texts.first ?? "") != nil { return "聊天记录" }
    if footer.contains("小程序") { return "小程序" }
    if footer.contains("视频号") { return "视频号" }
    if footer.contains("名片") { return "名片" }
    if all.contains("微信转账") || footer.contains("转账") { return "转账" }
    if all.contains("微信红包") || footer.contains("红包") { return "红包" }
    if footer.contains("位置") { return "位置" }
    if regexFirst(#"(^|\n)\s*\d+(\.\d+)?\s*(B|KB|MB|GB|K|M|G)\s*($|\n)"#, all) != nil { return "文件" }
    return "链接"
}

/// 把切出来的一条消息整理成发送人、时间、正文。
func composeOcrRow(_ r: OcrRow, wrapEdge: CGFloat, calendar cal: Calendar) -> ComposedRow {
    var nameLines = r.nameLines.sorted { $0.x0 < $1.x0 }
    var date = r.dateLine.flatMap { parseOcrDate($0.text, calendar: cal) }
    if date == nil {
        // 昵称太长时，日期可能和昵称被识别成同一行
        for i in nameLines.indices {
            if let m = regexFirst(kOcrDatePattern, nameLines[i].text), let d = parseOcrDate(nameLines[i].text, calendar: cal) {
                date = d
                nameLines[i].text = (nameLines[i].text as NSString).replacingCharacters(in: m.range, with: "")
                break
            }
        }
    }
    let name = nameLines.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")

    // 图形：相互重叠的并成一块
    var graphics: [InkBlob] = []
    for b in r.blobs.filter({ $0.isGraphic }).sorted(by: { $0.rect.minY < $1.rect.minY }) {
        if let i = graphics.firstIndex(where: { $0.rect.insetBy(dx: -3, dy: -3).intersects(b.rect) }) {
            let merged = graphics[i].rect.union(b.rect)
            graphics[i].fill = (graphics[i].fill * Double(graphics[i].rect.width * graphics[i].rect.height)
                                + b.fill * Double(b.rect.width * b.rect.height)) / Double(merged.width * merged.height)
            graphics[i].colorful = max(graphics[i].colorful, b.colorful)
            graphics[i].animated = graphics[i].animated || b.animated
            graphics[i].rect = merged
        } else {
            graphics.append(b)
        }
    }
    var parts: [(y: CGFloat, text: String)] = []
    var used: [DocLine] = []
    var free: [DocLine] = []
    var inside: [[DocLine]] = Array(repeating: [], count: graphics.count)
    for l in r.lines {
        let c = CGPoint(x: (l.x0 + l.x1) / 2, y: l.midY)
        if let i = graphics.firstIndex(where: { $0.rect.insetBy(dx: -3, dy: -3).contains(c) }) {
            inside[i].append(l)
        } else {
            free.append(l)
        }
    }
    for (i, g) in graphics.enumerated() {
        let ls = inside[i].sorted { abs($0.midY - $1.midY) > 5 ? $0.midY < $1.midY : $0.x0 < $1.x0 }
        // 卡片：固定宽度的白底块，里面有正常字号、靠左缩进的文字
        let cardText = ls.filter { $0.height >= 9.5 && $0.x0 >= g.rect.minX + 5 && $0.x0 <= g.rect.minX + 150 }
        let looksLikeCard = abs(g.rect.width - kOcrCardWidth) <= 5 && g.fill >= 0.9 && g.colorful < 0.3
            && cardText.contains { $0.x0 <= g.rect.minX + 16 }
        if looksLikeCard {
            let texts = cardText.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            parts.append((y: g.rect.minY, text: "[" + cardLabel(texts) + "] " + texts.joined(separator: "\n")))
            used += cardText
        } else if g.animated {
            parts.append((y: g.rect.minY, text: "[动画表情]"))
        } else if let d = ls.first(where: { regexFirst(#"^\d{1,2}:\d{2}(:\d{2})?$"#, $0.text.trimmingCharacters(in: .whitespaces)) != nil }) {
            parts.append((y: g.rect.minY, text: "[视频] " + d.text.trimmingCharacters(in: .whitespaces)))
        } else {
            parts.append((y: g.rect.minY, text: "[图片]"))
        }
    }
    if !free.isEmpty {
        parts.append((y: free.map { $0.y0 }.min() ?? 0, text: joinWrappedLines(free, wrapEdge: wrapEdge)))
        used += free
    }
    // 没被文字解释掉的零散小块：彩色的是表情符号，其余的是没认出来的内容
    var unread = false
    let loose = r.blobs.filter { !$0.isGraphic }.sorted { $0.rect.minY < $1.rect.minY }
    let emojiCount = loose.filter { $0.colorful >= 0.3 }.count
    if emojiCount > 0 {
        parts.append((y: loose.first { $0.colorful >= 0.3 }?.rect.minY ?? 0, text: Array(repeating: "[表情符号]", count: min(emojiCount, 20)).joined()))
    }
    if loose.contains(where: { $0.colorful < 0.3 }) {
        unread = true
        parts.append((y: loose.first { $0.colorful < 0.3 }?.rect.minY ?? 0, text: "[未识别]"))
    }
    parts.sort { $0.y < $1.y }
    var content = parts.map { $0.text }.filter { !$0.isEmpty }.joined(separator: "\n")
    if content.isEmpty { content = kNonTextPlaceholder }
    let conf = used.map { $0.conf }.min() ?? 1
    return ComposedRow(name: name, date: date, content: content, conf: conf, avatarSig: r.avatarSig, gapBefore: r.gapBefore, unread: unread)
}

/// 用头像给识别出的昵称纠错：同一个头像的消息里，取出现最多的昵称；
/// 个别行昵称没识别出来或者识别错了个别字时，改用这个昵称。昵称完全识别不出的人记为「未识别昵称N」。
func canonicalNames(_ rows: [ComposedRow]) -> [String] {
    var centers: [[Int]] = []
    var cluster = [Int](repeating: -1, count: rows.count)
    for (i, r) in rows.enumerated() where !r.avatarSig.isEmpty {
        if let c = centers.firstIndex(where: { avatarDistance($0, r.avatarSig) < 10 }) {
            cluster[i] = c
        } else {
            centers.append(r.avatarSig)
            cluster[i] = centers.count - 1
        }
    }
    var counts: [[String: Int]] = Array(repeating: [:], count: centers.count)
    for (i, r) in rows.enumerated() where cluster[i] >= 0 && !r.name.isEmpty {
        counts[cluster[i]][r.name, default: 0] += 1
    }
    var unnamed = 0
    let majority: [String] = counts.map { c in
        if let best = c.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) { return best.key }
        unnamed += 1
        return "未识别昵称\(unnamed)"
    }
    return rows.enumerated().map { i, r in
        guard cluster[i] >= 0 else { return r.name }
        let m = majority[cluster[i]]
        if r.name.isEmpty || namesMatch(r.name, m) { return m }
        // 头像相同基本就是同一个人：两个字以上的昵称只差个别字时，也按多数的写法
        let a = normalizeName(r.name), b = normalizeName(m)
        if a.count >= 2, b.count >= 2, editDistance(a, b) <= max(1, max(a.count, b.count) / 3) { return m }
        return r.name
    }
}

/// 两个头像特征的平均色差。
func avatarDistance(_ a: [Int], _ b: [Int]) -> Int {
    guard a.count == b.count, !a.isEmpty else { return Int.max }
    var sum = 0
    for i in a.indices { sum += abs(a[i] - b[i]) }
    return sum / a.count
}

/// canonicalNames 的逐条版本：消息按旧→新逐条喂入，内存里只留每个头像类别的特征和昵称计数。
/// 全部喂完后 seal，再用 resolve 得到每条消息纠正后的昵称。结果和 canonicalNames 一致。
final class NameCanon {
    private var centers: [[Int]] = []
    private var counts: [[String: Int]] = []
    private var majority: [String] = []

    /// 记下一条消息的头像和昵称，返回它的头像类别（没有头像特征时为 -1）。
    func add(sig: [Int], name: String) -> Int {
        guard !sig.isEmpty else { return -1 }
        var c = centers.firstIndex(where: { avatarDistance($0, sig) < 10 }) ?? -1
        if c < 0 {
            centers.append(sig)
            counts.append([:])
            c = centers.count - 1
        }
        if !name.isEmpty { counts[c][name, default: 0] += 1 }
        return c
    }

    func seal() {
        var unnamed = 0
        majority = counts.map { c in
            if let best = c.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) { return best.key }
            unnamed += 1
            return "未识别昵称\(unnamed)"
        }
    }

    func resolve(cluster: Int, name: String) -> String {
        guard cluster >= 0, cluster < majority.count else { return name }
        let m = majority[cluster]
        if name.isEmpty || namesMatch(name, m) { return m }
        // 头像相同基本就是同一个人：两个字以上的昵称只差个别字时，也按多数的写法
        let a = normalizeName(name), b = normalizeName(m)
        if a.count >= 2, b.count >= 2, editDistance(a, b) <= max(1, max(a.count, b.count) / 3) { return m }
        return name
    }
}

/// 一条整理好的消息 → 输出用的 Message（index 之后再编）。name 是纠正后的昵称。
func ocrMessage(_ r: ComposedRow, name: String, senders: [String: (sender: String, name: String)], calendar cal: Calendar) -> Message {
    var sender = "unknown"
    var shown = name
    if let s = senders[name] {
        sender = s.sender
        shown = s.name
    }
    var type = guessType(r.content)
    if type == "system" { type = "text" }
    var m = Message(index: 0, time: r.date.map { isoString($0, cal) } ?? "", timeSource: r.date != nil ? "exact" : "",
                    sender: sender, senderName: shown, type: type, content: r.content, date: r.date)
    m.conf = r.conf
    return m
}

func gapMarkerMessage() -> Message {
    return Message(index: 0, time: "", timeSource: "", sender: "system", senderName: "", type: "gap",
                   content: "[导出缺口：此处可能有未采集到的消息]", date: nil)
}

/// rows 为旧→新。
func buildOcrMessages(_ rows: [ComposedRow], calendar cal: Calendar, chatName: String, ownName: String?) -> [Message] {
    let names = canonicalNames(rows)
    let senders = classifySenders(names, chatName: chatName, ownName: ownName)
    var out: [Message] = []
    for (i, r) in rows.enumerated() {
        out.append(ocrMessage(r, name: names[i], senders: senders, calendar: cal))
        // 新→旧方向上「这条上方有缺口」，换成旧→新就是缺口在这条之后
        if r.gapBefore { out.append(gapMarkerMessage()) }
    }
    for i in out.indices { out[i].index = i + 1 }
    return out
}

/// 一次性处理的做法（边采边写之前的实现）：全部数据都在内存里，切分、整理、筛选一次完成。
/// 现在只用来对照：--verify-stream 和自测用它证明边采边写的结果没有变。
func legacyOcrMessages(lines: [DocLine], avatars: [DocAvatar], blobs: [InkBlob], gapsAt: [CGFloat], width: CGFloat, docEnd: CGFloat,
                       dropLast: Bool, calendar cal: Calendar, chatName: String, ownName: String?,
                       since: Date?, maxMessages: Int?) -> [Message] {
    var rows = splitRows(lines: lines, avatars: avatars, blobs: blobs, gapsAt: gapsAt, width: width, docEnd: docEnd)
    if dropLast, !rows.isEmpty { rows.removeLast() }   // 最下面那条可能还没露全
    var wrapEdge = width - kOcrWrapMargin
    for r in rows {
        for l in r.lines where l.x0 < kOcrContentLeft + 14 && l.x1 > wrapEdge && l.x1 < width - 60 { wrapEdge = l.x1 }
    }
    let composed = Array(rows.map { composeOcrRow($0, wrapEdge: wrapEdge, calendar: cal) }.reversed())
    var msgs = buildOcrMessages(composed, calendar: cal, chatName: chatName, ownName: ownName)
    if let s = since {
        msgs = msgs.filter { $0.date == nil || $0.date! >= s }
    }
    if let m = maxMessages, msgs.count > max(0, m) {
        msgs = Array(msgs.suffix(max(0, m)))
    }
    for i in msgs.indices { msgs[i].index = i + 1 }
    return msgs
}

// MARK: - 进度文件（截图识别模式边采边写）
//
// 采集时，消息一旦确定就追加到 <会话名>.progress.jsonl 并从内存里丢掉；结束时从这个文件生成 CSV / JSON。
// 文件里存的是「切好的原始消息」（文字行的文本和位置、图块、头像特征），不是整理好的正文：
// 折行边界、每个头像对应的昵称、谁是自己，都要看过全部消息才能定，所以整理放在收尾时做。
// 这样做还有一个好处：以后整理规则改了，或者 --me-name 给错了，可以从进度文件重新生成，不用重新采集。
//
// 每行一个 JSON 对象，按采集顺序（新→旧）追加，用 "t" 区分类型：
//   header  开头一条：会话名、时区、窗口尺寸、筛选参数、是不是分段采集（segment）、增量接在哪一份后面（update_of）等
//   row     一条消息的原始数据
//   ckpt    每批末尾一条：累计条数、长图坐标等（留给以后做断点续跑）
//   end     正常结束时写一条（是否采到头、是否按 --max-messages / --since 停下、结束原因）；没有它说明进程是中途被杀掉的
// 小数都写成字符串，读回来和原值逐位相同。读的时候忽略不认识的类型和键。

let kJournalFormat = "wechat-ui-export.ocr-progress"
let kJournalVersion = 1
let kOcrSourceLabel = "WeChat for Mac chat-history window (screenshots + OCR)"

func journalNum(_ v: CGFloat) -> String { return "\"" + Double(v).description + "\"" }
func journalNum(_ v: Double) -> String { return "\"" + v.description + "\"" }
func journalNum(_ v: Float) -> String { return "\"" + v.description + "\"" }

func journalLine(_ l: DocLine) -> String {
    return "[" + jsonString(l.text) + "," + journalNum(l.x0) + "," + journalNum(l.x1) + "," + journalNum(l.y0) + ","
        + journalNum(l.y1) + "," + journalNum(l.conf) + "]"
}

func journalBlob(_ b: InkBlob) -> String {
    return "[" + journalNum(b.rect.origin.x) + "," + journalNum(b.rect.origin.y) + "," + journalNum(b.rect.size.width) + ","
        + journalNum(b.rect.size.height) + "," + journalNum(b.fill) + "," + journalNum(b.colorful) + "," + (b.animated ? "true" : "false") + "]"
}

private let kHexDigits = Array("0123456789abcdef".utf8)

/// 头像特征（每个值 0～255）写成十六进制串。
func journalSig(_ sig: [Int]) -> String {
    var bytes = [UInt8]()
    bytes.reserveCapacity(sig.count * 2)
    for v in sig {
        let b = min(255, max(0, v))
        bytes.append(kHexDigits[b >> 4])
        bytes.append(kHexDigits[b & 15])
    }
    return String(decoding: bytes, as: UTF8.self)
}

func parseJournalSig(_ s: String) -> [Int]? {
    let u = Array(s.utf8)
    guard u.count % 2 == 0 else { return nil }
    func val(_ c: UInt8) -> Int? {
        switch c {
        case 48...57: return Int(c) - 48
        case 97...102: return Int(c) - 87
        default: return nil
        }
    }
    var out = [Int]()
    out.reserveCapacity(u.count / 2)
    var i = 0
    while i < u.count {
        guard let a = val(u[i]), let b = val(u[i + 1]) else { return nil }
        out.append(a << 4 | b)
        i += 2
    }
    return out
}

func journalRow(_ r: OcrRow, n: Int) -> String {
    var s = "{\"t\":\"row\",\"n\":\(n),\"top\":" + journalNum(r.top) + ",\"bot\":" + journalNum(r.bottom)
    s += ",\"gap\":" + (r.gapBefore ? "true" : "false")
    s += ",\"sig\":\"" + journalSig(r.avatarSig) + "\""
    s += ",\"nm\":[" + r.nameLines.map(journalLine).joined(separator: ",") + "]"
    s += ",\"dt\":" + (r.dateLine.map(journalLine) ?? "null")
    s += ",\"ls\":[" + r.lines.map(journalLine).joined(separator: ",") + "]"
    s += ",\"bs\":[" + r.blobs.map(journalBlob).joined(separator: ",") + "]}"
    return s
}

func parseJournalNum(_ a: Any?) -> Double? { return (a as? String).flatMap { Double($0) } }

func parseJournalLine(_ a: Any?) -> DocLine? {
    guard let v = a as? [Any], v.count == 6, let text = v[0] as? String,
          let x0 = parseJournalNum(v[1]), let x1 = parseJournalNum(v[2]), let y0 = parseJournalNum(v[3]), let y1 = parseJournalNum(v[4]),
          let conf = (v[5] as? String).flatMap({ Float($0) }) else { return nil }
    return DocLine(text: text, x0: CGFloat(x0), x1: CGFloat(x1), y0: CGFloat(y0), y1: CGFloat(y1), conf: conf)
}

func parseJournalBlob(_ a: Any?) -> InkBlob? {
    guard let v = a as? [Any], v.count == 7,
          let x = parseJournalNum(v[0]), let y = parseJournalNum(v[1]), let w = parseJournalNum(v[2]), let h = parseJournalNum(v[3]),
          let fill = parseJournalNum(v[4]), let colorful = parseJournalNum(v[5]), let animated = v[6] as? Bool else { return nil }
    var b = InkBlob(rect: CGRect(x: x, y: y, width: w, height: h), fill: fill, colorful: colorful)
    b.animated = animated
    return b
}

func parseJournalRow(_ obj: [String: Any]) -> OcrRow? {
    guard let top = parseJournalNum(obj["top"]), let bot = parseJournalNum(obj["bot"]), let gap = obj["gap"] as? Bool,
          let sig = (obj["sig"] as? String).flatMap(parseJournalSig),
          let nm = obj["nm"] as? [Any], let ls = obj["ls"] as? [Any], let bs = obj["bs"] as? [Any] else { return nil }
    var row = OcrRow(top: CGFloat(top), bottom: CGFloat(bot), avatarSig: sig)
    row.gapBefore = gap
    for a in nm {
        guard let l = parseJournalLine(a) else { return nil }
        row.nameLines.append(l)
    }
    if let d = obj["dt"], !(d is NSNull) {
        guard let l = parseJournalLine(d) else { return nil }
        row.dateLine = l
    }
    for a in ls {
        guard let l = parseJournalLine(a) else { return nil }
        row.lines.append(l)
    }
    for a in bs {
        guard let b = parseJournalBlob(a) else { return nil }
        row.blobs.append(b)
    }
    return row
}

func journalHeader(chatName: String, ownName: String?, timeZone: TimeZone, started: Date, width: CGFloat, scale: CGFloat,
                   listHeight: CGFloat, since: Date?, maxMessages: Int?, segment: Bool = false, updateOf: String? = nil,
                   continueOf: String? = nil) -> String {
    var s = "{\"t\":\"header\",\"format\":" + jsonString(kJournalFormat) + ",\"v\":\(kJournalVersion)"
    s += ",\"chat\":" + jsonString(chatName)
    s += ",\"me_name\":" + (ownName.map(jsonString) ?? "null")
    s += ",\"tz\":" + jsonString(timeZone.identifier)
    s += ",\"started\":" + journalNum(started.timeIntervalSince1970)
    s += ",\"source\":" + jsonString(kOcrSourceLabel)
    // segment：这次采集不是一份从最新一条开始的完整备份（--from-current、--update 或 --continue），恢复时不能当成完整的备份
    s += ",\"segment\":" + (segment ? "true" : "false")
    if let u = updateOf { s += ",\"update_of\":" + jsonString(u) }
    if let c = continueOf { s += ",\"continue_of\":" + jsonString(c) }
    s += ",\"width\":" + journalNum(width) + ",\"scale\":" + journalNum(scale) + ",\"list_height\":" + journalNum(listHeight)
    s += ",\"since\":" + (since.map { journalNum($0.timeIntervalSince1970) } ?? "null")
    s += ",\"max_messages\":" + (maxMessages.map { String($0) } ?? "null") + "}"
    return s
}

/// 进度文件的写入端：只追加。
final class JournalWriter {
    let path: String
    private var fd: Int32
    private var goodLength: off_t = 0
    private var lastSync = Date()

    init?(path: String) {
        self.path = path
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd < 0 { return nil }
    }

    /// 追加一批记录（一次写入）。写不进去时把文件截回这一批之前的长度，免得中间留下半行，返回 false。
    func append(_ text: String) -> Bool {
        guard fd >= 0 else { return false }
        let bytes = Array(text.utf8)
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + off, bytes.count - off) }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            off += n
        }
        if off < bytes.count {
            _ = ftruncate(fd, goodLength)
            _ = lseek(fd, goodLength, SEEK_SET)
            return false
        }
        goodLength += off_t(bytes.count)
        if Date().timeIntervalSince(lastSync) >= 5 { sync() }
        return true
    }

    /// 让已经写入的内容真正落到磁盘上（进程被杀不需要这一步，断电才需要）。
    func sync() {
        guard fd >= 0 else { return }
        if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
        lastSync = Date()
    }

    func close() {
        guard fd >= 0 else { return }
        sync()
        _ = Darwin.close(fd)
        fd = -1
    }
}

/// 把收集器里已经确定的消息写进进度文件。采集循环和自测都用它。
final class JournalFlusher {
    let col: OcrCollector
    let writer: JournalWriter
    private(set) var rowsWritten = 0
    private var pending = ""        // 上一次没能写进去的内容，下一次一起写
    private var failures = 0

    init(col: OcrCollector, writer: JournalWriter) {
        self.col = col
        self.writer = writer
    }

    func writeHeader(_ header: String) -> Bool {
        return writer.append(header + "\n")
    }

    /// 取出已经确定的消息并追加到进度文件。返回 false 表示连续几次都写不进去，应当停止采集。
    func flush(all: Bool, dropLast: Bool = false, steps: Int, oldest: Date?, lowMatches: Int) -> Bool {
        let rows = col.takeSettled(all: all, dropLast: dropLast)
        if rows.isEmpty && pending.isEmpty { return true }
        var text = ""
        for r in rows {
            rowsWritten += 1
            text += journalRow(r, n: rowsWritten) + "\n"
        }
        var c = "{\"t\":\"ckpt\",\"rows\":\(rowsWritten),\"committed_px\":\(col.committedPx),\"doc_top_px\":\(col.docTopPx)"
        c += ",\"flushed_top\":" + journalNum(col.flushedTop) + ",\"avatars\":\(col.avatarTotal),\"gaps\":\(col.gapTotal),\"steps\":\(steps)"
        c += ",\"oldest\":" + (oldest.map { journalNum($0.timeIntervalSince1970) } ?? "null")
        c += ",\"low_matches\":\(lowMatches),\"rescued\":\(col.rescued)}"
        text += c + "\n"
        if writer.append(pending + text) {
            pending = ""
            failures = 0
            return true
        }
        pending += text
        failures += 1
        return failures < 3
    }

    func writeEnd(complete: Bool, limit: Bool = false, stopReason: String, steps: Int, lowMatches: Int) {
        var e = "{\"t\":\"end\",\"complete\":" + (complete ? "true" : "false") + ",\"limit\":" + (limit ? "true" : "false")
        e += ",\"stop_reason\":" + jsonString(stopReason)
        e += ",\"rows\":\(rowsWritten),\"gaps\":\(col.gapTotal),\"steps\":\(steps),\"low_matches\":\(lowMatches),\"rescued\":\(col.rescued)}"
        _ = writer.append(pending + e + "\n")
        pending = ""
        writer.sync()
    }
}

/// 进度文件的读取端。文件用内存映射打开，只把每条消息在文件里的位置记在内存里。
struct JournalFile {
    let data: Data
    var header: [String: Any] = [:]
    var end: [String: Any]?
    var lastCkpt: [String: Any]?
    var rowStarts: [Int] = []       // 文件里的顺序，即新→旧
    var rowEnds: [Int] = []
    var badLines = 0                // 损坏的行（不含末尾写了一半的那一行）

    init?(path: String) {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return nil }
        data = d
        let rowPrefix = Array("{\"t\":\"row\",".utf8)
        let ckptPrefix = Array("{\"t\":\"ckpt\",".utf8)
        var ckptRange: Range<Int>?
        var others: [Range<Int>] = []
        let count = d.count
        d.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            func hasPrefix(_ at: Int, _ end: Int, _ p: [UInt8]) -> Bool {
                guard end - at >= p.count else { return false }
                return p.withUnsafeBytes { memcmp(base + at, $0.baseAddress!, p.count) == 0 }
            }
            var a = 0
            while a < count {
                // 只认以换行结尾的行：最后一个换行之后的内容是写了一半的，丢掉
                guard let nl = memchr(base + a, 0x0A, count - a) else { break }
                let b = base.distance(to: UnsafeRawPointer(nl))
                if b > a {
                    if hasPrefix(a, b, rowPrefix) {
                        rowStarts.append(a)
                        rowEnds.append(b)
                    } else if hasPrefix(a, b, ckptPrefix) {
                        ckptRange = a..<b
                    } else {
                        others.append(a..<b)
                    }
                }
                a = b + 1
            }
        }
        func parse(_ r: Range<Int>) -> [String: Any]? {
            return (try? JSONSerialization.jsonObject(with: d.subdata(in: r))) as? [String: Any]
        }
        for r in others {
            guard let obj = parse(r) else {
                badLines += 1
                continue
            }
            switch obj["t"] as? String {
            case "header": header = obj
            case "end": end = obj
            default: break
            }
        }
        if let r = ckptRange { lastCkpt = parse(r) }
    }

    var rowCount: Int { return rowStarts.count }

    /// 第 i 条消息（文件里的顺序）。解析不了时返回 nil。
    func row(_ i: Int) -> OcrRow? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data.subdata(in: rowStarts[i]..<rowEnds[i]))) as? [String: Any] else { return nil }
        return parseJournalRow(obj)
    }
}

struct JournalExportConfig {
    var chatName: String
    var ownName: String?
    var since: Date?
    var maxMessages: Int?
    var calendar: Calendar
    var now: Date
    var csvPath: String
    var jsonPath: String
    var width: CGFloat
    var debugLayout = false
    // 下面四项只有增量备份（--update）用
    var dropOldest = 0             // 最旧的多少条上次已经备份过，不输出（仍参与折行边界和昵称的判断）
    var leadingGap = false         // 上次备份的最后一条和第一条新增之间有一段没采到：开头先写一个缺口标记
    var indexOffset = 0            // 序号从 indexOffset + 1 开始
    var countWrittenGaps = false   // 汇总里的缺口数按实际写出的缺口标记算（重叠部分的缺口不算）
    // 下面四项只有接着上次的导出往更早采（--continue）用
    var dropNewest = 0             // 进度文件开头（最新）的多少行上次已经导出过，不输出（仍参与折行边界和昵称的判断）
    var appendBase: ExportFileReader?   // 新采到的消息写完之后，把上次导出的消息接在后面，序号顺延
    var skipBaseOldest = 0         // 上次导出最早的几条不要了（换成这次重新采到的完整版本）
    var baseGaps = 0               // 上次导出里的缺口数
}

/// 从进度文件生成最终的 CSV / JSON。文件里是新→旧，这里按旧→新读两遍：
/// 第一遍求出要看过全部消息才能定的量（折行边界、每个头像对应的昵称、筛选后的条数），第二遍边整理边写出。
func exportFromJournal(_ j: JournalFile, stats inStats: ExportStats, config c: JournalExportConfig,
                       onSuccess: () -> Void, onFailure: () -> String) -> Int32 {
    let n = j.rowCount
    let defaultEdge = c.width - kOcrWrapMargin
    var wrapEdge = defaultEdge
    let canon = NameCanon()
    var clusters = [Int32](repeating: -1, count: n)
    var valid = [Bool](repeating: false, count: n)
    var namePairs = Set<String>()        // 「头像类别 + 识别出的昵称」的不同组合，用来求全部不同的最终昵称
    let filter = ExportFilter(since: c.since, maxMessages: c.maxMessages)
    var noTime = 0, unread = 0, lowConf = 0, bad = j.badLines
    var ordinal = 0, writtenGaps = 0
    if c.leadingGap {
        filter.count(date: nil, hasConf: false)
        writtenGaps += 1
    }
    for i in stride(from: n - 1, through: 0, by: -1) {
        autoreleasepool {
            guard let row = j.row(i) else {
                bad += 1
                return
            }
            valid[i] = true
            for l in row.lines where l.x0 < kOcrContentLeft + 14 && l.x1 > wrapEdge && l.x1 < c.width - 60 { wrapEdge = l.x1 }
            // 昵称、时间、置信度和折行边界无关，这一遍先用默认值整理
            let r = composeOcrRow(row, wrapEdge: defaultEdge, calendar: c.calendar)
            let k = canon.add(sig: row.avatarSig, name: r.name)
            clusters[i] = Int32(k)
            namePairs.insert("\(k)\u{1}\(r.name)")
            ordinal += 1
            if ordinal <= c.dropOldest || i < c.dropNewest { return }
            filter.count(date: r.date, hasConf: true)
            if r.gapBefore {
                filter.count(date: nil, hasConf: false)
                writtenGaps += 1
            }
            if r.date == nil { noTime += 1 }
            if r.unread { unread += 1 }
            if r.conf < 0.4 { lowConf += 1 }
        }
    }
    canon.seal()
    /// 上次导出的消息（--continue）：去掉最早的 skipBaseOldest 条之后逐条给出
    func baseMessages(_ body: (Message) throws -> Void) throws {
        guard let reader = c.appendBase else { return }
        var skip = c.skipBaseOldest
        try reader.forEach { m in
            if skip > 0 && m.type != "gap" {
                skip -= 1
                return true
            }
            try body(m)
            return true
        }
    }
    do {
        try baseMessages { filter.count(date: $0.date, hasConf: $0.conf != nil) }
    } catch {
        print("✗ 读不出上次的导出：\(error.localizedDescription)（\(onFailure())）")
        return 1
    }
    filter.indexOffset = c.indexOffset
    filter.seal()
    var names = Set<String>()
    for p in namePairs {
        let parts = p.split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false)
        names.insert(canon.resolve(cluster: Int(parts[0]) ?? -1, name: parts.count > 1 ? String(parts[1]) : ""))
    }
    let senders = classifySenders(Array(names), chatName: c.chatName, ownName: c.ownName)

    var stats = inStats
    if c.countWrittenGaps { stats.gaps = writtenGaps + c.baseGaps }
    stats.extra.insert("文字识别：置信度偏低的消息 \(lowConf) 条（见 ocr_conf 列），含未识别内容的 \(unread) 条，没读出时间的 \(noTime) 条", at: 0)
    if bad > 0 {
        stats.complete = false
        stats.extra.append("⚠ 进度文件里有 \(bad) 行损坏，已跳过")
    }
    return finishExport(filter: filter, stats: stats, chatName: c.chatName, csvPath: c.csvPath, jsonPath: c.jsonPath,
                        now: c.now, calendar: c.calendar, onSuccess: onSuccess, onFailure: onFailure) { emit in
        var ordinal = -c.dropOldest
        if c.leadingGap { try emit(gapMarkerMessage()) }
        for i in stride(from: n - 1, through: 0, by: -1) where valid[i] {
            try autoreleasepool {
                guard let row = j.row(i) else { return }
                ordinal += 1
                if ordinal <= 0 || i < c.dropNewest { return }
                let r = composeOcrRow(row, wrapEdge: wrapEdge, calendar: c.calendar)
                if c.debugLayout && (r.unread || r.date == nil || r.conf < 0.4 || r.content.hasPrefix("[")) {
                    let t = r.date.map { isoString($0, c.calendar) } ?? "无时间"
                    print("    [\(ordinal)] \(t) conf=\(r.conf) \(maskText(r.content.replacingOccurrences(of: "\n", with: "⏎"), limit: 60))")
                }
                try emit(ocrMessage(r, name: canon.resolve(cluster: Int(clusters[i]), name: r.name), senders: senders, calendar: c.calendar))
                if r.gapBefore { try emit(gapMarkerMessage()) }
            }
        }
        try baseMessages(emit)
    }
}

// MARK: - 增量备份（export --update）
//
// 只导出上次备份之后的消息。做法：读上次导出（JSON）的末尾；照常从最新一条往更早采，
// 采到比上次备份末尾更早的二十来条就停下；把这二十来条和上次备份的末尾按顺序整体对齐，
// 找到上次备份最后一条在新采集里的位置，它之后的才是新增的。
// 同一条消息两次采集的结果不完全一样（文字识别会差一两个字、换行位置不同、动画表情可能被认成图片、
// 昵称的纠正结果也可能不同），所以比对时只看「同一分钟 + 正文大致相同」，不要求逐字段相等。

let kUpdateTailCount = 40      // 上次备份的末尾取多少条来对齐
let kUpdateHeadCount = 80      // 新采集里最旧的多少条参与对齐（平时）
let kUpdateHeadMax = 600       // 上次备份末尾那一分钟里消息特别多时，最多放宽到多少条
let kUpdateOverlap = 22        // 数到多少条比锚点更早的消息后停下

private let gISOParser: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx"
    return f
}()

/// isoString 的逆运算。带时区，得到的是绝对时刻。
func parseISOTime(_ s: String) -> Date? {
    return s.isEmpty ? nil : gISOParser.date(from: s)
}

/// 导出 JSON 里的一条消息。
func parseExportItem(_ obj: [String: Any]) -> Message? {
    guard let index = obj["index"] as? Int, let time = obj["time"] as? String, let type = obj["type"] as? String,
          let content = obj["content"] as? String else { return nil }
    var m = Message(index: index, time: time, timeSource: (obj["time_source"] as? String) ?? "", sender: (obj["sender"] as? String) ?? "unknown",
                    senderName: (obj["sender_name"] as? String) ?? "", type: type, content: content, date: parseISOTime(time))
    if let c = obj["ocr_conf"] as? Double { m.conf = Float(c) }
    return m
}

struct ExportFileInfo {
    var meta: [String: Any] = [:]
    var tail: [Message] = []      // 末尾的消息（旧→新），包括缺口标记
    var lastIndex = 0             // 最后一条消息的序号；一条消息都没有时是 first_index − 1
    var ownName: String?          // sender 为 me 的消息的昵称
}

/// 读一份导出的 JSON：文件头的元数据、末尾 tailCount 条非缺口消息、自己的昵称。
func readExportFile(path: String, tailCount: Int) -> ExportFileInfo? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped), !data.isEmpty else { return nil }
    return readExportByLines(data, tailCount: tailCount) ?? readExportWhole(data, tailCount: tailCount)
}

/// 本脚本写出的 JSON 每条消息占一行，所以从后往前按行读，不用把整份文件解析进内存。
/// 文件不是这个格式（比如被别的工具重新排过版）时返回 nil。
func readExportByLines(_ data: Data, tailCount: Int) -> ExportFileInfo? {
    let marker = Data("\"messages\": [".utf8)
    guard let r = data.range(of: marker, options: [], in: 0..<min(data.count, 1 << 16)),
          let meta = (try? JSONSerialization.jsonObject(with: data.subdata(in: 0..<r.upperBound) + Data("]}".utf8))) as? [String: Any] else { return nil }
    var info = ExportFileInfo()
    info.meta = meta
    let floor = r.upperBound
    let meMarker = Array("\"sender\": \"me\"".utf8)
    var reversed: [Message] = []
    var nonGap = 0
    var sawMessage = false
    var bad = false
    data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
        guard let base = buf.baseAddress else { return }
        let p = base.assumingMemoryBound(to: UInt8.self)
        var end = data.count
        while end > floor {
            var i = end - 1
            while i >= floor && p[i] != 0x0A { i -= 1 }
            var a = i + 1, b = end
            end = max(i, floor)
            while a < b && (p[a] == 0x20 || p[a] == 0x09 || p[a] == 0x0D) { a += 1 }
            while b > a && (p[b - 1] == 0x20 || p[b - 1] == 0x09 || p[b - 1] == 0x0D || p[b - 1] == 0x2C) { b -= 1 }
            if b <= a { continue }
            if p[a] != 0x7B {
                // 文件结尾的 ] 和 }；别的内容说明不是一条消息一行
                if b - a == 1 && (p[a] == 0x5D || p[a] == 0x7D) && !sawMessage { continue }
                bad = true
                return
            }
            let collecting = nonGap < tailCount
            if !collecting {
                // 末尾已经取够了，只是继续往前找自己的昵称
                if info.ownName != nil { return }
                let hit = meMarker.withUnsafeBytes { memmem(base + a, b - a, $0.baseAddress!, meMarker.count) != nil }
                if !hit { continue }
            }
            guard let obj = (try? JSONSerialization.jsonObject(with: data.subdata(in: a..<b))) as? [String: Any],
                  let m = parseExportItem(obj) else {
                bad = true
                return
            }
            if !sawMessage {
                sawMessage = true
                info.lastIndex = m.index
            }
            if info.ownName == nil && m.sender == "me" && !m.senderName.isEmpty { info.ownName = m.senderName }
            if collecting {
                reversed.append(m)
                if m.type != "gap" { nonGap += 1 }
            }
        }
    }
    if bad { return nil }
    if !sawMessage { info.lastIndex = ((meta["first_index"] as? Int) ?? 1) - 1 }
    info.tail = reversed.reversed()
    return info
}

/// 整份解析（文件不是一条消息一行时的退路）。
func readExportWhole(_ data: Data, tailCount: Int) -> ExportFileInfo? {
    guard var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let items = dict["messages"] as? [[String: Any]] else { return nil }
    dict["messages"] = nil
    var info = ExportFileInfo()
    info.meta = dict
    let msgs = items.compactMap(parseExportItem)
    guard msgs.count == items.count else { return nil }
    info.lastIndex = msgs.last?.index ?? ((dict["first_index"] as? Int) ?? 1) - 1
    info.ownName = msgs.last { $0.sender == "me" && !$0.senderName.isEmpty }?.senderName
    var reversed: [Message] = []
    var nonGap = 0
    for m in msgs.reversed() where nonGap < tailCount {
        reversed.append(m)
        if m.type != "gap" { nonGap += 1 }
    }
    info.tail = reversed.reversed()
    return info
}

/// 上次的备份：增量采集要接在它后面。
struct UpdateBase {
    var path: String
    var fileName: String
    var chat: String
    var lastIndex: Int        // 最后一条消息的序号，增量的序号从它 + 1 开始
    var tail: [Message]       // 末尾的非缺口消息（旧→新），最多 kUpdateTailCount 条
    var anchor: Date          // 锚点时间：采到比它更早的若干条就可以停了
    var ownName: String?      // 上次备份里自己的昵称
}

/// 读出一份导出的末尾。增量文件之间成链（元数据里的 update_of / first_index）：
/// 最新一份不足 kUpdateTailCount 条时，顺着链往前补，但只有序号接得上才继续往前
/// （上一份可能被同一天的全量导出覆盖过）。
func loadUpdateBase(path: String) -> UpdateBase? {
    guard let first = readExportFile(path: path, tailCount: kUpdateTailCount) else { return nil }
    var tail = first.tail.filter { $0.type != "gap" }
    var ownName = first.ownName
    var cur = first
    var curPath = path
    var hops = 0
    while tail.count < kUpdateTailCount, hops < 200, let prevName = cur.meta["update_of"] as? String, let firstIndex = cur.meta["first_index"] as? Int {
        let dir = (curPath as NSString).deletingLastPathComponent
        let prevPath = (dir as NSString).appendingPathComponent((prevName as NSString).lastPathComponent)
        guard prevPath != curPath, let prev = readExportFile(path: prevPath, tailCount: kUpdateTailCount - tail.count),
              prev.lastIndex + 1 == firstIndex else { break }
        tail = prev.tail.filter { $0.type != "gap" } + tail
        if ownName == nil { ownName = prev.ownName }
        cur = prev
        curPath = prevPath
        hops += 1
    }
    if tail.count > kUpdateTailCount { tail = Array(tail.suffix(kUpdateTailCount)) }
    // 锚点取最后 5 个时间的中位数：只看最后一条的话，它的日期万一识别错了（比如年份错成未来），以后每次增量都会接不上
    let dated = tail.compactMap { $0.date }.suffix(5).sorted()
    guard !dated.isEmpty else { return nil }
    return UpdateBase(path: path, fileName: (path as NSString).lastPathComponent, chat: (first.meta["chat"] as? String) ?? "",
                      lastIndex: first.lastIndex, tail: tail, anchor: dated[dated.count / 2], ownName: ownName)
}

/// 这份导出不能当增量基准的原因；可以用时返回 nil。
/// 从主聊天窗口采集的导出（--source main），时间取自分隔条，只是近似值，没法按「同一分钟」和新采集对齐。
func updateBaseProblem(_ b: UpdateBase) -> String? {
    if b.tail.contains(where: { $0.timeSource == "separator" }) {
        return "\(b.fileName) 是用 --source main 从主聊天窗口采集的，时间只是近似值，不能作为增量备份的基准。请先做一次全量导出（不加 --source main）"
    }
    return nil
}

/// 文件名是不是某个会话的导出：<会话名>[_recovered[N]]_<8 位日期>[_update[N]].json。
/// 分段文件（_part-）不算：它不是从最新一条开始的，或者没和上一份接上。
func isUpdateBaseName(_ file: String, chatName: String) -> Bool {
    let stem = NSRegularExpression.escapedPattern(for: sanitizeFileName(chatName).precomposedStringWithCanonicalMapping)
    return regexFirst("^" + stem + "(_recovered\\d*)?_\\d{8}(_update\\d*)?\\.json$", file.precomposedStringWithCanonicalMapping) != nil
}

/// 在输出目录里找这个会话最近的一份导出：文件名符合、文件头里的会话名相同，取末尾时间最新的。
func findUpdateBase(outDir: String, chatName: String) -> UpdateBase? {
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: outDir)) ?? []).sorted()
    var best: UpdateBase?
    for f in files where isUpdateBaseName(f, chatName: chatName) {
        guard let b = loadUpdateBase(path: (outDir as NSString).appendingPathComponent(f)), b.chat == chatName,
              updateBaseProblem(b) == nil else { continue }
        if let cur = best, (b.anchor, b.lastIndex) < (cur.anchor, cur.lastIndex) { continue }
        best = b
    }
    return best
}

enum UpdateRequest {
    case none
    case base(UpdateBase)
    case failed(String)
}

/// --update / --update-from 和别的选项的冲突。只看命令行，不碰微信。
func updateArgsProblem(_ args: Args) -> String? {
    let explicit = args.opts["update-from"]
    guard args.flags.contains("update") || explicit != nil else { return nil }
    if explicit == nil && !args.positional.isEmpty {
        return "--update 不带参数；要指定上次的导出文件，请用 --update-from <文件>"
    }
    let conflicts: [(String, Bool)] = [
        ("--since", args.opts["since"] != nil), ("--max-messages", args.opts["max-messages"] != nil),
        ("--from-current", args.flags.contains("from-current")), ("--verify-stream", args.flags.contains("verify-stream")),
        ("--source main", args.opts["source"] == "main"),
    ]
    if let c = conflicts.first(where: { $0.1 }) { return "--update 不能和 \(c.0) 同时使用" }
    if let p = explicit, !FileManager.default.fileExists(atPath: p) { return "找不到 --update-from 指定的文件：\(p)" }
    return nil
}

/// export 的参数里不碰微信就能发现的问题。在把微信带到前台之前检查：参数写错时不该先抢走焦点。
func exportArgsProblem(_ args: Args) -> String? {
    if args.opts["max-messages"] != nil && (args.int("max-messages") ?? 0) <= 0 { return "--max-messages 应为正整数" }
    if let s = args.opts["since"], parseTimeLabel(s, now: Date(), calendar: Calendar.current) == nil {
        return "--since 的日期格式应为 yyyy-MM-dd"
    }
    return continueArgsProblem(args) ?? updateArgsProblem(args)
}

/// 处理 --update / --update-from：检查不能同时用的选项，找到上次的备份。
func resolveUpdateBase(_ args: Args, outDir: String, chatName: String) -> UpdateRequest {
    let explicit = args.opts["update-from"]
    guard args.flags.contains("update") || explicit != nil else { return .none }
    if let problem = updateArgsProblem(args) { return .failed(problem) }
    if let p = explicit {
        guard let b = loadUpdateBase(path: p) else {
            return .failed("--update-from 指定的文件读不出消息（需要本脚本导出的 JSON，且里面至少有一条带时间的消息）：\(p)")
        }
        if let problem = updateBaseProblem(b) { return .failed(problem) }
        return .base(b)
    }
    if chatName == "chat" {
        return .failed("没能从窗口标题读出会话名，无法自动找上次的导出。请用 --name 指定会话名，或者用 --update-from <文件> 指定上次的导出")
    }
    guard let b = findUpdateBase(outDir: outDir, chatName: chatName) else {
        return .failed("在 \(outDir) 里没找到这个会话之前的导出（\(sanitizeFileName(chatName))_<日期>.json）。"
                       + "第一次备份请去掉 --update；导出文件放在别处时用 --update-from <文件> 指定")
    }
    return .base(b)
}

/// 采到哪里可以停：数到 need 条比锚点更早的消息。
/// 按条数而不是按「见过的最早时间」：一条日期被识别错不会让采集提前停下。
struct UpdateStop {
    let anchor: Date
    let need: Int
    private(set) var older = 0

    init(anchor: Date, need: Int = kUpdateOverlap) {
        self.anchor = anchor
        self.need = need
    }

    mutating func see(_ date: Date) {
        if date < anchor { older += 1 }
    }

    var reached: Bool { return older >= need }
}

/// 新采集里最旧的多少条参与对齐。dates 是新采集里最旧的若干条消息的时间（旧→新）。
/// 平时是 kUpdateHeadCount 条；上次备份末尾那一分钟里消息特别多时要多取，保证这一段盖得住上次备份的最后一条。
func updateHeadCount(dates: [Date?], anchor: Date) -> Int {
    let limit = anchor.addingTimeInterval(60)
    var last = -1
    for (i, d) in dates.enumerated() {
        if let d = d, d < limit { last = i }
    }
    return min(dates.count, max(kUpdateHeadCount, last + 1 + 12))
}

struct AlignResult {
    var connected = false
    var cut = 0               // 新采集（旧→新）的前 cut 条在上次备份里已经有了；之后的是新增
    var matched = 0           // 吻合的条数
    var compared = 0          // 参与比对的上次备份末尾的条数
    var overlapOld = 0        // 其中这次采集重新采到的那一段有多少条（从第一处吻合到末尾）
    var unmatchedOverlap = 0  // 重叠部分里没对上的新采集条数
    var unmatchedOldTail = 0  // 上次备份最后有几条没对上（可能之后被撤回，也可能是识别差异）
    var reason = ""           // 没接上的原因
}

private let kMediaTypes: Set<String> = ["image", "sticker", "video", "non_text"]

/// 比对用的正文：去掉全部空白和换行（两次采集的折行位置可能不同），最多取前 200 个字。
func alignText(_ m: Message) -> String {
    return String(m.content.filter { !$0.isWhitespace }.prefix(200))
}

/// 两条消息是不是同一条（新旧两次采集各一条）。
func sameForAlign(_ a: Message, _ ka: String, _ b: Message, _ kb: String) -> Bool {
    if let x = a.date, let y = b.date, abs(x.timeIntervalSince(y)) >= 60 { return false }
    // 图片、动画表情、视频只有占位文字，而且同一个动画表情两次可能分别被认成 [动画表情] 和 [图片]
    if kMediaTypes.contains(a.type) && kMediaTypes.contains(b.type) { return true }
    if ka == kb { return true }
    let longer = max(ka.count, kb.count)
    // 一两个字的消息要求完全相同：差一个字就是另一句话了
    let limit = longer < 3 ? 0 : max(1, longer * 3 / 10)
    if limit == 0 || abs(ka.count - kb.count) > limit { return false }
    return editDistance(ka, kb) <= limit
}

/// 把上次备份的末尾 old 和新采集里最旧的一段 new（都是旧→新）对齐。
/// 求两段的最长公共子序列，取「达到完整长度的最短 new 前缀」：边界那一分钟里有重复的短消息时宁可多留不丢。
/// 用子序列而不是逐位比较：上次备份之后撤回、删除过末尾的某条消息时仍然能对上。
func alignWithPrevious(old: [Message], new: [Message]) -> AlignResult {
    var res = AlignResult()
    let n = old.count, m = new.count
    res.compared = n
    guard n > 0, m > 0 else {
        res.reason = m == 0 ? "这次没有采到消息" : "上次的备份里没有可以比对的消息"
        return res
    }
    let ko = old.map(alignText), kn = new.map(alignText)
    var same = [Bool](repeating: false, count: n * m)
    for i in 0..<n {
        for j in 0..<m { same[i * m + j] = sameForAlign(old[i], ko[i], new[j], kn[j]) }
    }
    let w = m + 1
    var dp = [Int](repeating: 0, count: (n + 1) * w)
    for i in 1...n {
        for j in 1...m {
            dp[i * w + j] = same[(i - 1) * m + (j - 1)] ? dp[(i - 1) * w + (j - 1)] + 1 : max(dp[(i - 1) * w + j], dp[i * w + (j - 1)])
        }
    }
    let total = dp[n * w + m]
    res.matched = total
    guard total > 0 else {
        res.reason = "新采集到的消息和上次备份的末尾没有一条对得上"
        return res
    }
    var cut = 1
    while dp[n * w + cut] < total { cut += 1 }
    // 回溯出一组配对
    var i = n, j = cut
    var lastOld = -1, firstOld = n, firstNew = cut
    while i > 0 && j > 0 {
        if same[(i - 1) * m + (j - 1)] && dp[i * w + j] == dp[(i - 1) * w + (j - 1)] + 1 {
            lastOld = max(lastOld, i - 1)
            firstOld = i - 1
            firstNew = j - 1
            i -= 1
            j -= 1
        } else if dp[(i - 1) * w + j] >= dp[i * w + (j - 1)] {
            i -= 1
        } else {
            j -= 1
        }
    }
    res.cut = cut
    res.overlapOld = n - firstOld
    res.unmatchedOverlap = (cut - firstNew) - total
    res.unmatchedOldTail = n - 1 - lastOld
    if total < min(3, n) {
        res.reason = "只对上了 \(total) 条，不足以确认位置"
    } else if lastOld < n - 10 {
        res.reason = "上次备份的最后 10 条在新采集里都没有找到"
    } else if Double(total) < Double(lastOld - firstOld + 1) * 0.6 {
        res.reason = "对上的部分断断续续（\(lastOld - firstOld + 1) 条里只对上 \(total) 条）"
    } else {
        res.connected = true
    }
    return res
}

func printUpdateBase(_ base: UpdateBase?, chatName: String, calendar cal: Calendar) {
    guard let b = base else { return }
    print("增量备份：接在 \(b.fileName) 之后（它最后一条的序号是 \(b.lastIndex)，时间约 \(isoString(b.anchor, cal))）")
    if !b.chat.isEmpty && b.chat != chatName {
        print("提示：这份导出的会话名是「\(b.chat)」，和当前的「\(chatName)」不同，请确认没有指错文件。")
    }
}

/// 消息都在内存里时（直接读界面模式）的增量收尾。msgs 为旧→新，含缺口标记。
func finishUpdate(msgs: [Message], base b: UpdateBase, reachedBase: Bool, stats inStats: ExportStats, chatName: String, outBase: String,
                  now: Date, calendar cal: Calendar, partialPath: String, savePartial: () -> Void) -> Int32 {
    var stats = inStats
    let real = msgs.indices.filter { msgs[$0].type != "gap" }
    let cand = real.prefix(kUpdateHeadMax).map { msgs[$0] }
    let head = Array(cand.prefix(updateHeadCount(dates: cand.map { $0.date }, anchor: b.anchor)))
    let d = decideUpdate(base: b, head: head, reachedBase: reachedBase, stopReason: stats.stopReason, outBase: outBase, now: now)
    stats.extra += d.notes
    stats.limitReached = false
    stats.complete = d.align.connected
    var out = msgs
    var offset = 0
    if d.align.connected {
        // 上次备份的最后一条及之前的都不要；它后面紧跟的缺口标记留着（它和第一条新增之间有一段没采到）
        out = Array(msgs[(real[d.align.cut - 1] + 1)...])
        offset = b.lastIndex
        stats.metaExtra = d.metaExtra
        stats.gaps = out.filter { $0.type == "gap" }.count
        if !out.contains(where: { $0.type != "gap" }) {
            try? FileManager.default.removeItem(atPath: partialPath)
            if !stats.quiet {
                print("\n结束：\(stats.stopReason)（滚动 \(stats.steps) 次，用时 \(Int(Date().timeIntervalSince(stats.started))) 秒）")
                for line in stats.extra { print("  " + line) }
                print("  上次备份之后没有新消息，没有写出文件。")
            }
            return 0
        }
    }
    return finishExport(msgs: out, stats: stats, chatName: chatName, base: outBase, now: now, calendar: cal, maxMessages: nil, sinceDate: nil,
                        paths: d.paths, indexOffset: offset, savePartial: savePartial)
}

/// 截图识别模式的增量收尾：把进度文件里最旧的一段和上次备份的末尾对齐，把结果写进 config 和 stats。
/// 返回 true 表示接上了但没有新消息（不用写文件）。
func applyUpdate(base b: UpdateBase, journal: JournalFile, reachedBase: Bool, outBase: String,
                 config: inout JournalExportConfig, stats: inout ExportStats) -> Bool {
    let head = journalOldestMessages(journal, count: kUpdateHeadMax, width: config.width, calendar: config.calendar)
    let use = updateHeadCount(dates: head.msgs.map { $0.date }, anchor: b.anchor)
    let d = decideUpdate(base: b, head: Array(head.msgs.prefix(use)), reachedBase: reachedBase, stopReason: stats.stopReason,
                         outBase: outBase, now: config.now)
    stats.extra += d.notes
    stats.limitReached = false
    stats.complete = d.align.connected
    config.csvPath = d.paths.csv
    config.jsonPath = d.paths.json
    guard d.align.connected else { return false }
    stats.metaExtra = d.metaExtra
    config.dropOldest = d.align.cut
    config.leadingGap = head.gapBefore[d.align.cut - 1]
    config.indexOffset = b.lastIndex
    config.countWrittenGaps = true
    return !head.more && head.msgs.count == d.align.cut
}

/// 增量文件的路径：<base>_<日期>_update.csv / .json，已存在则 _update2、_update3…
func updatePaths(base: String, date: Date) -> (csv: String, json: String) {
    let plain = exportPaths(base: base, date: date)
    let stem = String(plain.json.dropLast(5))
    var k = 1
    while true {
        let s = stem + "_update" + (k == 1 ? "" : String(k))
        if !FileManager.default.fileExists(atPath: s + ".csv") && !FileManager.default.fileExists(atPath: s + ".json") {
            return (s + ".csv", s + ".json")
        }
        k += 1
    }
}

/// 分段文件名里的后缀。分段文件不是从最新一条开始的（--from-current），或者没能和上一份接上（--update 失败），
/// 所以不会被 --update 当成基准。
func partStamp(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HHmmss"
    return "_part-" + f.string(from: date)
}

/// 增量收尾时的决定：接上了没有、写到哪里、汇总里要说明什么。
struct UpdateDecision {
    var align: AlignResult
    var paths: (csv: String, json: String)
    var notes: [String] = []
    var metaExtra: [(String, String)] = []
}

/// head 是新采集里最旧的一段（旧→新，不含缺口标记）；reachedBase 表示采集是采到了上次备份的位置才停的。
func decideUpdate(base b: UpdateBase, head: [Message], reachedBase: Bool, stopReason: String, outBase: String, now: Date) -> UpdateDecision {
    var ar = alignWithPrevious(old: b.tail, new: head)
    if !ar.connected && !reachedBase {
        ar.reason = "采集在到达上次备份的位置之前就停了（\(stopReason)）"
    }
    if ar.connected {
        var d = UpdateDecision(align: ar, paths: updatePaths(base: outBase, date: now))
        d.metaExtra = [("update_of", jsonString(b.fileName)), ("first_index", String(b.lastIndex + 1))]
        d.notes.append("增量：接在 \(b.fileName) 之后；这次重新采到了它末尾的 \(ar.overlapOld) 条，其中 \(ar.matched) 条对上了；序号从 \(b.lastIndex + 1) 开始")
        if ar.unmatchedOverlap > 0 {
            d.notes.append("重叠部分有 \(ar.unmatchedOverlap) 条和上次备份没对上（多半是文字识别的差异），没有写进增量")
        }
        if ar.unmatchedOldTail > 0 {
            d.notes.append("⚠ 上次备份的最后 \(ar.unmatchedOldTail) 条在这次采集里没有找到（可能之后被撤回了，也可能是识别差异）。"
                           + "如果是后者，增量开头的 \(ar.unmatchedOldTail) 条（序号 \(b.lastIndex + 1) 起）可能和上次备份的末尾重复，请核对")
        }
        return d
    }
    var d = UpdateDecision(align: ar, paths: exportPaths(base: outBase + partStamp(now), date: now))
    d.notes.append("⚠ 没能和上次的备份（\(b.fileName)）接上：\(ar.reason)")
    d.notes.append("  这次采到的内容写成了分段文件，不会被下次 --update 当成基准；下次 --update 仍然从 \(b.fileName) 接起")
    d.notes.append("  反复接不上时，请去掉 --update 做一次全量导出")
    return d
}

/// 进度文件里最旧的 count 条消息（旧→新），只用于和上次备份对齐：用默认的折行边界整理，不纠正昵称。
/// more 表示除了这些之外进度文件里还有更新的消息。
func journalOldestMessages(_ j: JournalFile, count: Int, width: CGFloat, calendar cal: Calendar) -> (msgs: [Message], gapBefore: [Bool], more: Bool) {
    var msgs: [Message] = []
    var gaps: [Bool] = []
    var i = j.rowCount - 1
    while i >= 0 && msgs.count < count {
        if let row = j.row(i) {
            let r = composeOcrRow(row, wrapEdge: width - kOcrWrapMargin, calendar: cal)
            msgs.append(ocrMessage(r, name: r.name, senders: [:], calendar: cal))
            gaps.append(r.gapBefore)
        }
        i -= 1
    }
    return (msgs, gaps, i >= 0)
}

// MARK: - 接着上次的导出往更早采（export --continue）
//
// 上次的导出没采到最早一条就停了（被中断、窗口被挡住、微信没响应，或者被误判成到头）时不用从头再来：
// export --continue 先把窗口滚到上次停下的位置（seekContinueStart），从那里接着往更早采，采完把新采到的消息并进上次的文件。
// 文件里的消息按旧→新排、序号 1 是最早的一条，所以新采到的（更早的）消息排在前面，整份文件重新从 1 编号。
// 做法和增量备份（--update）方向相反：先往回（更新的方向）滚几屏，让这次采集的开头和上次导出最早的一段重叠；
// 收尾时把重叠的部分对齐（alignWithPrevious，两边都倒过来用），找到上次导出最早一条在这次采集里的位置，比它更早的才是新的。

/// 按文件里的顺序（旧→新）读一份导出的 JSON。本脚本写出的 JSON 每条消息占一行，逐行读，不用整份解析进内存。
struct ExportFileReader {
    let data: Data
    let meta: [String: Any]
    private let start: Int            // 消息数组开始的位置
    private let whole: [Message]?     // 文件不是一条消息一行时（被别的工具重新排过版），整份解析出来的消息

    init?(path: String) {
        guard let d = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped), !d.isEmpty else { return nil }
        let marker = Data("\"messages\": [".utf8)
        if let r = d.range(of: marker, options: [], in: 0..<min(d.count, 1 << 16)),
           let m = (try? JSONSerialization.jsonObject(with: d.subdata(in: 0..<r.upperBound) + Data("]}".utf8))) as? [String: Any] {
            // 第一条读得出来就按行读
            let byLines = ExportFileReader(data: d, meta: m, start: r.upperBound, whole: nil)
            if (try? byLines.forEach { _ in false }) != nil {
                self = byLines
                return
            }
        }
        guard var dict = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any], let items = dict["messages"] as? [[String: Any]] else { return nil }
        dict["messages"] = nil
        let msgs = items.compactMap(parseExportItem)
        guard msgs.count == items.count else { return nil }
        self.init(data: d, meta: dict, start: 0, whole: msgs)
    }

    private init(data: Data, meta: [String: Any], start: Int, whole: [Message]?) {
        self.data = data
        self.meta = meta
        self.start = start
        self.whole = whole
    }

    /// 逐条给出消息（旧→新）。body 返回 false 时提前停止；遇到读不出来的行抛出错误。
    func forEach(_ body: (Message) throws -> Bool) throws {
        if let w = whole {
            for m in w where try !body(m) { return }
            return
        }
        let count = data.count
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            let p = base.assumingMemoryBound(to: UInt8.self)
            var a = start
            while a < count {
                var e = a
                while e < count && p[e] != 0x0A { e += 1 }
                var x = a, y = e
                a = e + 1
                while x < y && (p[x] == 0x20 || p[x] == 0x09 || p[x] == 0x0D) { x += 1 }
                while y > x && (p[y - 1] == 0x20 || p[y - 1] == 0x09 || p[y - 1] == 0x0D || p[y - 1] == 0x2C) { y -= 1 }
                if y <= x { continue }
                if p[x] != 0x7B {
                    // 文件结尾的 ] 和 }
                    if y - x == 1 && (p[x] == 0x5D || p[x] == 0x7D) { continue }
                    throw ExportError(message: "上次的导出文件里有读不懂的内容（第 \(x) 字节处）")
                }
                guard let obj = (try? JSONSerialization.jsonObject(with: data.subdata(in: x..<y))) as? [String: Any],
                      let m = parseExportItem(obj) else {
                    throw ExportError(message: "上次的导出文件里有一条消息读不出来（第 \(x) 字节处）")
                }
                if try !body(m) { return }
            }
        }
    }
}

/// 要接着往更早采的那份导出。
struct ContinueBase {
    var path: String              // JSON 文件
    var csvPath: String           // 同名的 CSV
    var fileName: String
    var chat: String
    var reader: ExportFileReader
    var head: [Message]           // 最早的非缺口消息（旧→新），最多 kUpdateTailCount 条
    var anchor: Date              // 最早几条消息的时间的中位数：这次采集的开头要退到比它新的地方
    var count: Int                // 消息总数（含缺口标记）
    var gaps: Int
    var complete: Bool            // 文件头里记的「已采到最早一条」
    var ownName: String?
}

func loadContinueBase(path: String) -> ContinueBase? {
    guard let reader = ExportFileReader(path: path) else { return nil }
    var head: [Message] = []
    var own: String?
    var total = 0
    let known = reader.meta["message_count"] as? Int
    do {
        try reader.forEach { m in
            total += 1
            if m.type != "gap" && head.count < kUpdateTailCount { head.append(m) }
            if own == nil && m.sender == "me" && !m.senderName.isEmpty { own = m.senderName }
            // 开头取够了、自己的昵称也找到了、总数文件头里有：不用读完
            return !(head.count >= kUpdateTailCount && own != nil && known != nil)
        }
    } catch {
        return nil
    }
    // 取最早 5 个时间的中位数：只看第一条的话，它的日期万一识别错了就会找错位置
    let dated = head.compactMap { $0.date }.prefix(5).sorted()
    guard !dated.isEmpty else { return nil }
    return ContinueBase(path: path, csvPath: String(path.dropLast(5)) + ".csv", fileName: (path as NSString).lastPathComponent,
                        chat: (reader.meta["chat"] as? String) ?? "", reader: reader, head: head, anchor: dated[dated.count / 2],
                        count: known ?? total, gaps: (reader.meta["gaps"] as? Int) ?? 0, complete: (reader.meta["complete"] as? Bool) ?? false,
                        ownName: own)
}

/// 这份导出不能接着往更早采的原因；可以时返回 nil。
func continueBaseProblem(_ b: ContinueBase) -> String? {
    if !b.path.hasSuffix(".json") { return "\(b.fileName) 不是 .json 文件" }
    if b.reader.meta["update_of"] != nil {
        return "\(b.fileName) 是一份增量文件（--update 写出的），它前面接的是上一份备份，不能往更早接。请指定最初的那份导出"
    }
    if let src = b.reader.meta["source"] as? String, src != kOcrSourceLabel {
        return "\(b.fileName) 不是截图识别模式导出的，--continue 只能接截图识别模式的导出"
    }
    if b.head.contains(where: { $0.timeSource == "separator" }) {
        return "\(b.fileName) 是用 --source main 从主聊天窗口采集的，时间只是近似值，没法和新采集对齐"
    }
    return nil
}

/// 文件名是不是某个会话的全量导出：<会话名>[_recovered[N]]_<8 位日期>.json。增量文件（_update）和分段文件（_part-）不算。
func isContinueBaseName(_ file: String, chatName: String) -> Bool {
    let stem = NSRegularExpression.escapedPattern(for: sanitizeFileName(chatName).precomposedStringWithCanonicalMapping)
    return regexFirst("^" + stem + "(_recovered\\d*)?_\\d{8}\\.json$", file.precomposedStringWithCanonicalMapping) != nil
}

/// 在输出目录里找这个会话最近一次写出的全量导出（按文件头里的 exported_at）。
func findContinueBase(outDir: String, chatName: String) -> ContinueBase? {
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: outDir)) ?? []).sorted()
    var best: (base: ContinueBase, at: Date)?
    for f in files where isContinueBaseName(f, chatName: chatName) {
        guard let b = loadContinueBase(path: (outDir as NSString).appendingPathComponent(f)), b.chat == chatName,
              continueBaseProblem(b) == nil else { continue }
        let at = (b.reader.meta["exported_at"] as? String).flatMap(parseISOTime) ?? .distantPast
        if let cur = best, at < cur.at { continue }
        best = (b, at)
    }
    return best?.base
}

enum ContinueRequest {
    case none
    case base(ContinueBase)
    case failed(String)
}

func wantsContinue(_ args: Args) -> Bool {
    return args.flags.contains("continue") || args.opts["continue-from"] != nil
}

/// --continue / --continue-from 和别的选项的冲突。只看命令行，不碰微信。
func continueArgsProblem(_ args: Args) -> String? {
    guard wantsContinue(args) else { return nil }
    let explicit = args.opts["continue-from"]
    if explicit == nil && !args.positional.isEmpty {
        return "--continue 不带参数；要指定接着哪一份导出，请用 --continue-from <文件>"
    }
    let conflicts: [(String, Bool)] = [
        ("--update", args.flags.contains("update") || args.opts["update-from"] != nil),
        ("--since", args.opts["since"] != nil), ("--max-messages", args.opts["max-messages"] != nil),
        ("--from-current", args.flags.contains("from-current")), ("--verify-stream", args.flags.contains("verify-stream")),
        ("--source main", args.opts["source"] == "main"),
    ]
    if let c = conflicts.first(where: { $0.1 }) { return "--continue 不能和 \(c.0) 同时使用" }
    if let p = explicit, !FileManager.default.fileExists(atPath: p) { return "找不到 --continue-from 指定的文件：\(p)" }
    return nil
}

/// 处理 --continue / --continue-from：找到要接着采的那份导出。
func resolveContinueBase(_ args: Args, outDir: String, chatName: String) -> ContinueRequest {
    guard wantsContinue(args) else { return .none }
    if let problem = continueArgsProblem(args) { return .failed(problem) }
    if let p = args.opts["continue-from"] {
        guard let b = loadContinueBase(path: p) else {
            return .failed("--continue-from 指定的文件读不出消息（需要本脚本导出的 JSON，且里面至少有一条带时间的消息）：\(p)")
        }
        if let problem = continueBaseProblem(b) { return .failed(problem) }
        return .base(b)
    }
    if chatName == "chat" {
        return .failed("没能从窗口标题读出会话名，无法自动找上次的导出。请用 --name 指定会话名，或者用 --continue-from <文件> 指定")
    }
    guard let b = findContinueBase(outDir: outDir, chatName: chatName) else {
        return .failed("在 \(outDir) 里没找到这个会话之前的导出（\(sanitizeFileName(chatName))_<日期>.json）。"
                       + "还没导出过请去掉 --continue；导出文件放在别处时用 --continue-from <文件> 指定")
    }
    return .base(b)
}

func printContinueBase(_ base: ContinueBase?, chatName: String, calendar cal: Calendar) {
    guard let b = base else { return }
    print("接着上次的导出往更早采：\(b.fileName)（\(b.count) 条，最早一条的时间约 \(isoString(b.anchor, cal))）")
    if !b.chat.isEmpty && b.chat != chatName {
        print("提示：这份导出的会话名是「\(b.chat)」，和当前的「\(chatName)」不同，请确认没有指错文件。")
    }
    if b.complete {
        print("提示：这份导出记的是「已采到最早一条」。这次仍然从窗口当前的位置往更早的方向再采，确认后面确实没有了。")
    }
}

/// 进度文件里和上次导出最早一段重叠的那部分（新→旧，即文件里的顺序），只用于对齐：用默认的折行边界整理，不纠正昵称。
/// rows 是每条消息在进度文件里的行号。
/// 平时这次采集的开头就在重叠的地方；窗口当时停在更靠上的位置时，先跳过比上次导出最早那一段更新的内容。
func journalJoinWindow(_ j: JournalFile, base b: ContinueBase, width: CGFloat, calendar cal: Calendar)
    -> (msgs: [Message], rows: [Int], reached: Bool, allNewer: Bool) {
    let n = j.rowCount
    let newestOfHead = (b.head.compactMap { $0.date }.max() ?? b.anchor).addingTimeInterval(60)
    func rowDate(_ i: Int) -> Date? {
        return autoreleasepool { j.row(i)?.dateLine.flatMap { parseOcrDate($0.text, calendar: cal) } }
    }
    // 找到第一处「连着几条都不比上次导出开头那一段更新」的地方（一条日期识别错不算）
    var start = 0
    var i = 0
    var recent: [(row: Int, inside: Bool)] = []
    var dated = 0, insideTotal = 0
    while i < n {
        if let d = rowDate(i) {
            dated += 1
            if d <= newestOfHead { insideTotal += 1 }
            recent.append((i, d <= newestOfHead))
            if recent.count > 5 { recent.removeFirst() }
            if recent.count >= 3 && recent.filter({ $0.inside }).count >= 3, let first = recent.first(where: { $0.inside }) {
                start = max(0, first.row - 12)
                break
            }
        }
        i += 1
    }
    let reached = i < n       // 这次采集有没有采到上次导出最早的那一段（或者比它更早的地方）
    if !reached { start = 0 }
    // 采到的每一条都比上次导出最早的那一段新（容许个别日期识别错）：还没滚到上次停下的地方
    let allNewer = !reached && dated > 0 && insideTotal * 10 <= dated
    var msgs: [Message] = []
    var rows: [Int] = []
    var older = 0
    i = start
    while i < n && msgs.count < kUpdateHeadMax && older < kUpdateOverlap {
        autoreleasepool {
            guard let row = j.row(i) else { return }
            let r = composeOcrRow(row, wrapEdge: width - kOcrWrapMargin, calendar: cal)
            msgs.append(ocrMessage(r, name: r.name, senders: [:], calendar: cal))
            rows.append(i)
            if let d = r.date, d < b.anchor.addingTimeInterval(-60) { older += 1 }
        }
        i += 1
    }
    return (msgs, rows, reached, allNewer)
}

enum ContinueOutcome: Equatable {
    case merged(added: Int)     // 接上了：新采到的并进上次的文件（config 已经改好，接着调 exportFromJournal）
    case nothingNew             // 接上了，但没有更早的消息，上次的文件不用动
    case notConnected           // 没接上：写成分段文件（config 已经改好）
    case notReached             // 这次采到的全是上次已经导出过的（还没到它最早的位置就停了）：没有可并的，上次的文件不用动
}

/// 上次导出最早的那一条 old 没对上，而这次采集里紧挨着的一条 new 是不是它更完整的版本
/// （上次停下时这条消息只露出一半，被截短了）。
func isFullerVersion(old: Message, new: Message) -> Bool {
    if let x = old.date, let y = new.date, abs(x.timeIntervalSince(y)) >= 60 { return false }
    if kMediaTypes.contains(old.type) && kMediaTypes.contains(new.type) { return true }
    let a = alignText(old), b = alignText(new)
    return a.count >= 2 && b.count > a.count && b.hasPrefix(a)
}

/// --continue 的收尾：把这次采集的开头和上次导出最早的一段对齐，把结果写进 config 和 stats。
/// complete 表示这次采集是不是采到了最早一条。
func applyContinue(base b: ContinueBase, journal: JournalFile, complete: Bool, outBase: String,
                   config: inout JournalExportConfig, stats: inout ExportStats) -> ContinueOutcome {
    let win = journalJoinWindow(journal, base: b, width: config.width, calendar: config.calendar)
    // 两边都倒成「新→旧」：上次导出最早的一条在末尾，这次采集里比它更早的排在后面，正好套用增量备份的对齐
    let ar = alignWithPrevious(old: b.head.reversed(), new: win.msgs)
    if !ar.connected && win.allNewer {
        // 采到的每一条都比上次导出最早的那一段新：窗口是从更新的位置开始的，还没滚到上次停下的地方就停了。
        // 这些消息上次的导出里都有，不用写成分段文件
        stats.complete = false
        stats.extra.append("⚠ 这次还没采到上次导出（\(b.fileName)）最早的位置就停了：采到的都是它已经有的消息，没有可以并进去的，上次的文件没有改动")
        stats.extra.append("  多半是微信在加载更早的消息时停了下来。稍等一会儿再运行 --continue")
        return .notReached
    }
    guard ar.connected else {
        let paths = exportPaths(base: outBase + partStamp(config.now), date: config.now)
        config.csvPath = paths.csv
        config.jsonPath = paths.json
        stats.complete = false
        stats.limitReached = false
        let why = win.msgs.isEmpty ? "这次没有采到消息"
            : (ar.matched == 0 ? "这次采集的开头和它最早的那一段没有一条对得上" : "只对上了 \(ar.matched) 条，不足以确认位置")
        stats.extra.append("⚠ 没能和上次的导出（\(b.fileName)）接上：\(why)")
        stats.extra.append("  多半是窗口的位置离上次停下的地方太远。这次采到的内容写成了分段文件，上次的文件没有改动")
        stats.extra.append("  可以把「聊天记录」窗口滚回上次停下的位置附近再运行 --continue；不行的话去掉 --continue 重新做一次全量导出")
        return .notConnected
    }
    let drop = win.rows[ar.cut - 1] + 1
    let added = journal.rowCount - drop
    var replaced = 0
    if ar.unmatchedOldTail == 1, ar.cut < win.msgs.count, isFullerVersion(old: b.head[0], new: win.msgs[ar.cut]) { replaced = 1 }
    if added == 0 && (b.complete || !complete) { return .nothingNew }
    config.csvPath = b.csvPath
    config.jsonPath = b.path
    config.dropNewest = drop
    config.appendBase = b.reader
    config.skipBaseOldest = replaced
    config.baseGaps = b.gaps
    config.countWrittenGaps = true
    stats.limitReached = false
    stats.extra.append("接着 \(b.fileName) 往更早采：这次重新采到了它最早的 \(ar.overlapOld) 条，其中 \(ar.matched) 条对上了；"
                       + "新采到更早的消息约 \(added) 条，已并进同一个文件，序号重新从 1 排起（原来的 \(b.count) 条顺延）")
    if replaced > 0 {
        stats.extra.append("上次导出最早的那一条当时只露出了一部分，已换成这次重新采到的完整版本")
    } else if ar.unmatchedOldTail > 0 {
        stats.extra.append("⚠ 上次导出最早的 \(ar.unmatchedOldTail) 条在这次采集里没有找到对应的（多半是文字识别的差异）。"
                           + "接缝处（序号 \(added + 1) 前后）可能有 \(ar.unmatchedOldTail) 条重复，请核对")
    }
    if ar.unmatchedOverlap > 0 {
        stats.extra.append("重叠部分有 \(ar.unmatchedOverlap) 条和上次的导出没对上（多半是文字识别的差异），以上次的为准")
    }
    return .merged(added: added)
}

// MARK: - 命令行参数

struct Args {
    var cmd: String
    var flags: Set<String> = []
    var opts: [String: String] = [:]
    var positional: [String] = []    // 不带 -- 的参数（recover 的进度文件路径）

    static let valued: Set<String> = ["depth", "max-nodes", "list-index", "list-id", "name", "out", "source", "max-messages",
                                      "since", "step", "max-step", "delay", "me-name", "idle-limit", "press", "click", "update-from",
                                      "continue-from"]

    init(_ argv: [String]) {
        cmd = argv.count > 1 ? argv[1] : "help"
        var i = 2
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                let key = String(a.dropFirst(2))
                if let eq = key.firstIndex(of: "=") {
                    opts[String(key[..<eq])] = String(key[key.index(after: eq)...])
                } else if Args.valued.contains(key), i + 1 < argv.count {
                    opts[key] = argv[i + 1]
                    i += 1
                } else {
                    flags.insert(key)
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func int(_ k: String) -> Int? { return opts[k].flatMap { Int($0) } }
    func double(_ k: String) -> Double? { return opts[k].flatMap { Double($0) } }
}

// MARK: - probe：探测界面结构

var gShowText = false

let kPublicRoles: Set<String> = ["AXList", "AXTable", "AXOutline", "AXScrollArea", "AXGroup", "AXButton", "AXToolbar",
                                 "AXSplitGroup", "AXTabGroup", "AXMenuButton", "AXPopUpButton", "AXRadioButton",
                                 "AXCheckBox", "AXTextField", "AXTextArea", "AXSplitter", "AXScrollBar"]
let kKnownChrome: Set<String> = ["微信", "WeChat", "Weixin", "消息", "Messages", "聊天记录", "Chat History", "搜索", "Search",
                                 "通讯录", "Contacts", "会话", "Chats", "聊天", "聊天信息", "Chat Info"]

func shown(_ s: String, private priv: Bool) -> String {
    let flat = s.replacingOccurrences(of: "\n", with: "⏎")
    if gShowText { return "«" + (flat.count > 80 ? String(flat.prefix(80)) + "…" : flat) + "»" }
    if kKnownChrome.contains(s) || (!priv && s.count <= 16) { return "«\(flat)»" }
    return maskText(s)
}

func describe(_ el: AXUIElement, inList: Bool) -> String {
    let v = axMulti(el, ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXIdentifier", "AXValue", "AXPosition", "AXSize"])
    let role = (v[0] as? String) ?? "?"
    let priv = inList || !kPublicRoles.contains(role)
    var s = role
    if let sub = v[1] as? String, !sub.isEmpty { s += "(\(sub))" }
    if let t = v[2] as? String, !t.isEmpty { s += " title=" + shown(t, private: priv) }
    if let d = v[3] as? String, !d.isEmpty { s += " desc=" + shown(d, private: priv) }
    if let id = v[4] as? String, !id.isEmpty { s += " id=«\(id)»" }
    if let val = v[5] {
        if let str = val as? String {
            if !str.isEmpty { s += " value=" + shown(str, private: true) }
        } else if let num = val as? NSNumber {
            s += " value=\(num)"
        } else {
            s += " value=<非文本>"
        }
    }
    let n = axChildCount(el)
    if n > 0 { s += " children=\(n)" }
    s += " " + fmtRect(rectFrom(v[6], v[7]))
    return s
}

func dumpTree(_ el: AXUIElement, indent: Int, depth: Int, maxDepth: Int, label: String) {
    print(String(repeating: " ", count: indent) + label + describe(el, inList: true))
    if depth >= maxDepth { return }
    let kids = axChildren(el)
    for (i, k) in kids.enumerated() {
        if i >= 12 {
            print(String(repeating: " ", count: indent + 2) + "… 还有 \(kids.count - 12) 个子元素")
            break
        }
        dumpTree(k, indent: indent + 2, depth: depth + 1, maxDepth: maxDepth, label: "└ ")
    }
}

func describeValue(_ v: AnyObject?) -> String {
    guard let v = v else { return "nil" }
    if let s = v as? String { return s.isEmpty ? "\"\"" : shown(s, private: true) }
    if let n = v as? NSNumber { return "\(n)" }
    if CFGetTypeID(v) == AXValueGetTypeID() {
        let av = v as! AXValue
        switch AXValueGetType(av) {
        case .cgPoint:
            var p = CGPoint.zero
            AXValueGetValue(av, .cgPoint, &p)
            return "point(\(Int(p.x)),\(Int(p.y)))"
        case .cgSize:
            var s = CGSize.zero
            AXValueGetValue(av, .cgSize, &s)
            return "size(\(Int(s.width))×\(Int(s.height)))"
        case .cgRect:
            var r = CGRect.zero
            AXValueGetValue(av, .cgRect, &r)
            return "rect(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height)))"
        case .cfRange:
            var r = CFRange()
            AXValueGetValue(av, .cfRange, &r)
            return "range(\(r.location),\(r.length))"
        default:
            return "<AXValue>"
        }
    }
    if CFGetTypeID(v) == AXUIElementGetTypeID() { return "<元素 " + (axStr(v as! AXUIElement, "AXRole") ?? "?") + ">" }
    if let arr = v as? [AnyObject] { return "<数组 \(arr.count) 项>" }
    return "<其他>"
}

/// probe --list-index N：列出某个列表的全部子元素，并打印最后几行的全部属性。
func dumpListDetail(_ i: Int, _ l: ListInfo, attrRows: Int) {
    let kids = axChildren(l.el)
    print("== 列表 " + describeList(i, l))
    for (j, k) in kids.enumerated() { print("  [\(j)] " + describe(k, inList: true)) }
    var done = 0
    for (j, k) in Array(kids.enumerated()).reversed() where done < attrRows {
        if (axStr(k, "AXIdentifier") ?? "") == "virtual_cell" { continue }
        done += 1
        print("  ── 行 [\(j)] 的全部属性")
        for name in axNames(k) where name != "AXParent" && name != "AXWindow" {
            print("     \(name) = " + describeValue(axCopy(k, name)))
        }
        var pnames: CFArray?
        if AXUIElementCopyParameterizedAttributeNames(k, &pnames) == .success, let arr = pnames as? [String], !arr.isEmpty {
            print("     参数化属性: " + arr.joined(separator: ", "))
        }
        let acts = axNames(k, actions: true)
        if !acts.isEmpty { print("     动作: " + acts.joined(separator: ", ")) }
    }
}

func runProbe(_ args: Args) -> Int32 {
    gShowText = args.flags.contains("show-text")
    guard ensureTrusted(prompt: true) else {
        printPermissionHelp()
        return 2
    }
    guard let (app, appEl) = findWeChat() else {
        print("✗ 没有找到正在运行的微信（bundle id \(kWeChatBundleID)）。")
        return 1
    }
    if let title = args.opts["press"] ?? args.opts["click"] {
        bringToFront(app, appEl)
        usleep(500_000)
        guard let btn = findElement(appEl, role: "AXButton", title: title) else {
            print("✗ 没找到标题为「\(title)」的按钮。")
            return 1
        }
        let ok = args.opts["click"] != nil ? clickCenter(btn) : press(btn)
        print("点击按钮「\(title)」：" + (ok ? "已点击" : "失败"))
        usleep(1_500_000)
    }
    if args.flags.contains("visual") {
        return runVisualProbe(app, appEl)
    }
    if let idx = args.int("list-index") {
        let lists = surveyLists(appEl)
        guard lists.indices.contains(idx) else {
            print("✗ 没有编号为 \(idx) 的列表（共 \(lists.count) 个）。")
            return 1
        }
        dumpListDetail(idx, lists[idx], attrRows: args.int("depth") ?? 3)
        return 0
    }
    if args.flags.contains("enhance") {
        let e1 = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let e2 = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        print("已尝试开启增强辅助功能：AXEnhancedUserInterface=\(e1.rawValue) AXManualAccessibility=\(e2.rawValue)")
        usleep(500_000)
    }
    let windows = axWindows(appEl)
    print("== 微信 pid=\(app.processIdentifier)，窗口 \(windows.count) 个" + (gShowText ? "（显示原文）" : "（文本已脱敏，只显示形状和长度）"))
    for (i, w) in windows.enumerated() {
        let isMain = (axCopy(w, "AXMain") as? Bool) == true ? " [主窗口]" : ""
        print("  [w\(i)] " + describe(w, inList: false) + isMain)
    }

    let maxDepth = args.int("depth") ?? 40
    let maxNodes = args.int("max-nodes") ?? 30000
    var nodes = 0
    var roleCount: [String: Int] = [:]
    var containers: [(el: AXUIElement, role: String, depth: Int, path: String)] = []
    var chrome: [String] = []
    let chromeRoles: Set<String> = ["AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXCheckBox",
                                    "AXTextField", "AXTextArea", "AXToolbar", "AXTabGroup"]

    func walk(_ el: AXUIElement, _ depth: Int, _ path: String, _ inList: Bool) {
        if nodes >= maxNodes || depth > maxDepth { return }
        nodes += 1
        let role = axStr(el, "AXRole") ?? "?"
        roleCount[role, default: 0] += 1
        let p = path.isEmpty ? role : path + ">" + role
        if kListRoles.contains(role) || role == "AXScrollArea" {
            containers.append((el, role, depth, p))
        }
        if !inList, chrome.count < 150 {
            let hasId = !(axStr(el, "AXIdentifier") ?? "").isEmpty
            if chromeRoles.contains(role) || (role == "AXStaticText" && hasId) {
                chrome.append("  d\(depth) " + describe(el, inList: false))
            }
        }
        let kids = axChildren(el)
        if kListRoles.contains(role) {
            for i in sampleIndexes(kids.count, head: 2, tail: 2) { walk(kids[i], depth + 1, p, true) }
        } else {
            for k in kids { walk(k, depth + 1, p, inList) }
        }
    }
    for w in windows { walk(w, 0, "", false) }

    print("\n== 角色统计（遍历了 \(nodes) 个节点，列表内部只抽样）")
    print("  " + roleCount.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: "  "))
    if interfaceHidden(appEl) {
        printHiddenHelp()
    }

    print("\n== 列表外的控件（按钮 / 输入框 / 带标识符的文本）")
    for line in chrome { print(line) }

    print("\n== 容器（列表 / 表格 / 滚动区）")
    for c in containers {
        print("  d\(c.depth) " + describe(c.el, inList: false))
        print("       路径: " + c.path)
    }

    let lists = surveyLists(appEl)
    print("\n== 列表编号（export 的 --list-index 用这个编号）")
    for (i, l) in lists.enumerated() { print("  " + describeList(i, l)) }

    for (i, l) in lists.enumerated() {
        let kids = axChildren(l.el)
        print("\n── 列表 #\(i) 的子元素样例（共 \(kids.count) 个）")
        print("   属性: " + axNames(l.el).joined(separator: ", "))
        let acts = axNames(l.el, actions: true)
        if !acts.isEmpty { print("   动作: " + acts.joined(separator: ", ")) }
        let vis = axChildren(l.el, "AXVisibleChildren")
        if !vis.isEmpty { print("   AXVisibleChildren: \(vis.count) 个") }
        if kids.isEmpty { continue }
        print("   首个子元素的属性: " + axNames(kids[0]).joined(separator: ", "))
        for idx in sampleIndexes(kids.count, head: 3, tail: 6) {
            dumpTree(kids[idx], indent: 4, depth: 0, maxDepth: 4, label: "[\(idx)] ")
        }
    }
    return 0
}

// MARK: - export：滚动采集并导出

var gInterrupted: sig_atomic_t = 0

/// 发一个滚轮事件。用像素单位：实测微信 4.2.1 对「行」单位的事件每次固定只滚 90 点（与滚动量无关），
/// 而像素单位的滚动距离大致等于给定值（略多几十点），可以一步滚大半屏。
func postScroll(at p: CGPoint, pixels: Int) {
    guard let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                           wheel1: Int32(pixels), wheel2: 0, wheel3: 0) else { return }
    ev.location = p
    ev.post(tap: .cghidEventTap)
}

/// 读取列表当前暴露的消息行，按屏幕从上到下排列。跳过零尺寸的占位行（virtual_cell）。
func readRows(_ list: AXUIElement) -> [Row] {
    var rows: [Row] = []
    for child in axChildren(list) {
        let v = axMulti(child, ["AXIdentifier", "AXTitle", "AXValue", "AXPosition", "AXSize"])
        if (v[0] as? String) == "virtual_cell" { continue }
        guard let frame = rectFrom(v[3], v[4]), frame.width >= 1, frame.height >= 1 else { continue }
        var text = (v[1] as? String) ?? ""
        if text.isEmpty { text = (v[2] as? String) ?? "" }
        rows.append(Row(text: text, frame: frame))
    }
    return rows.enumerated().sorted { a, b in
        let ya = a.element.frame!.minY
        let yb = b.element.frame!.minY
        return ya != yb ? ya < yb : a.offset < b.offset
    }.map { $0.element }
}

func chronological(_ rows: [Row], _ source: SourceProfile) -> [Row] {
    return source.newestFirst ? Array(rows.reversed()) : rows
}

/// 判断滚轮方向：返回的符号乘以滚动量，就是「往更早的消息」滚动。
func detectOlderSign(_ list: AXUIElement, center: CGPoint, newestFirst: Bool) -> Int {
    func displacement(_ a: [Row], _ b: [Row]) -> CGFloat? {
        for r in a {
            guard let fa = r.frame, a.filter({ $0 == r }).count == 1 else { continue }
            let hits = b.filter { $0 == r }
            if hits.count == 1, let fb = hits[0].frame { return fb.minY - fa.minY }
        }
        return nil
    }
    // 往更早的方向滚动时：旧→新的列表里行向下移（y 变大），新→旧的列表里行向上移（y 变小）
    let want: CGFloat = newestFirst ? -1 : 1
    let before = readRows(list)
    postScroll(at: center, pixels: 40)
    usleep(350_000)
    if let d = displacement(before, readRows(list)), abs(d) > 1 {
        postScroll(at: center, pixels: -40)
        usleep(350_000)
        return d * want > 0 ? 1 : -1
    }
    postScroll(at: center, pixels: -40)
    usleep(350_000)
    if let d = displacement(before, readRows(list)), abs(d) > 1 {
        postScroll(at: center, pixels: 40)
        usleep(350_000)
        return d * want > 0 ? -1 : 1
    }
    return newestFirst ? -1 : 1
}

func scrollToNewest(_ list: AXUIElement, center: CGPoint, olderSign: Int, newestFirst: Bool) {
    var last: String?
    var stable = 0
    for _ in 0..<3000 {
        postScroll(at: center, pixels: -olderSign * 400)
        usleep(80_000)
        let rows = readRows(list)
        let cur = newestFirst ? rows.first?.text : rows.last?.text
        if cur == last {
            stable += 1
            if stable >= 4 { break }
        } else {
            stable = 0
            last = cur
        }
    }
    usleep(400_000)
}

/// 在列表范围内找一个确实落在该列表上的点（没被别的窗口挡住），滚轮事件发到这里。
/// 例如「聊天记录」窗口浮在主窗口上方时，主窗口消息列表的中心点是被挡住的。
func pickScrollPoint(list: AXUIElement, frame: CGRect) -> CGPoint? {
    let system = AXUIElementCreateSystemWide()
    for fy in [0.5, 0.25, 0.75, 0.1, 0.9] as [CGFloat] {
        for fx in [0.5, 0.8, 0.2, 0.92, 0.08] as [CGFloat] {
            let p = CGPoint(x: frame.minX + frame.width * fx, y: frame.minY + frame.height * fy)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &hit) == .success, let el = hit else { continue }
            if CFEqual(el, list) { return p }
            if let parent = axCopy(el, "AXParent"), CFGetTypeID(parent) == AXUIElementGetTypeID(),
               CFEqual(parent as! AXUIElement, list) {
                return p
            }
        }
    }
    return nil
}

func findList(_ appEl: AXUIElement, id: String) -> ListInfo? {
    return surveyLists(appEl).first { $0.ident == id }
}

/// 找到当前会话的「聊天记录」窗口里的列表；窗口没开就点主窗口右上角的「聊天记录」按钮。
func openHistoryList(_ appEl: AXUIElement) -> ListInfo? {
    if let l = findList(appEl, id: kHistorySource.listID) { return l }
    for title in ["聊天记录", "Chat History"] {
        guard let btn = findElement(appEl, role: "AXButton", title: title) else { continue }
        _ = clickCenter(btn)   // 这个按钮对 AXPress 没有反应，只能模拟鼠标点击
        for _ in 0..<20 {
            usleep(200_000)
            if let l = findList(appEl, id: kHistorySource.listID) { return l }
        }
    }
    return nil
}

func detectChatName(_ appEl: AXUIElement) -> String? {
    var found: String?
    var nodes = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
        if found != nil || nodes > 5000 || depth > 30 { return }
        nodes += 1
        let v = axMulti(el, ["AXRole", "AXIdentifier", "AXValue", "AXTitle"])
        let role = (v[0] as? String) ?? ""
        let ident = (v[1] as? String) ?? ""
        if role == "AXStaticText", ident == "current_chat_name_label" || ident == "big_title_line_h_view" {
            if let s = (v[2] as? String) ?? (v[3] as? String), !s.isEmpty {
                found = s
                return
            }
        }
        if kListRoles.contains(role) { return }
        for c in axChildren(el) { walk(c, depth + 1) }
    }
    for w in axWindows(appEl) { walk(w, 0) }
    return found
}

func writePartial(_ rows: [Row], to path: String) {
    let lines = rows.map { "{\"sender_name\": \(jsonString($0.senderName)), \"text\": \(jsonString($0.text))}" }
    try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
}

/// 「从当前位置开始」的导出只是一段，文件名带上时刻，免得盖掉同一天已经导出的那一份。
func partSuffix(_ args: Args, now: Date) -> String {
    return args.flags.contains("from-current") ? partStamp(now) : ""
}

func runExport(_ args: Args) -> Int32 {
    if let problem = exportArgsProblem(args) {
        print("✗ " + problem)
        return 1
    }
    guard ensureTrusted(prompt: true) else {
        printPermissionHelp()
        return 2
    }
    // 导出要靠截图（截图识别模式的全部内容、直接读界面时的发送人），期间不让屏幕因为没人操作而熄灭或进屏保
    let awake = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "exporting chat history")
    defer { ProcessInfo.processInfo.endActivity(awake) }
    guard let (app, appEl) = findWeChat() else {
        print("✗ 没有找到正在运行的微信。")
        return 1
    }
    let source = args.opts["source"] == "main" ? kMainSource : kHistorySource
    bringToFront(app, appEl)
    usleep(600_000)
    let hidden = interfaceHidden(appEl)
    if hidden || args.opts["source"] == "ocr" || wantsContinue(args) {
        if hidden { print("微信没有向辅助功能接口开放界面内容，改用截图识别模式。") }
        return runExportOCR(args, app: app, appEl: appEl, hidden: hidden)
    }

    var picked: ListInfo?
    if let idx = args.int("list-index") {
        let lists = surveyLists(appEl)
        picked = lists.indices.contains(idx) ? lists[idx] : nil
    } else if let id = args.opts["list-id"] {
        picked = findList(appEl, id: id)
    } else if source.name == "history" {
        picked = openHistoryList(appEl)
    } else {
        picked = findList(appEl, id: source.listID)
    }
    guard let info = picked else {
        let lists = surveyLists(appEl)
        if lists.isEmpty && args.opts["list-index"] == nil && args.opts["list-id"] == nil {
            print("微信窗口里读不到任何列表，改用截图识别模式。")
            return runExportOCR(args, app: app, appEl: appEl, hidden: true)
        }
        print("✗ 没找到消息列表。请先在微信主窗口打开要导出的会话。当前窗口里的列表：")
        for (i, l) in lists.enumerated() { print("  " + describeList(i, l)) }
        return 1
    }
    let list = info.el

    var windowTitle = ""
    if let w = axCopy(list, "AXWindow"), CFGetTypeID(w) == AXUIElementGetTypeID() {
        let win = w as! AXUIElement
        AXUIElementPerformAction(win, "AXRaise" as CFString)
        windowTitle = axStr(win, "AXTitle") ?? ""
        usleep(400_000)
    }
    guard let lf = axFrame(list), lf.width > 10, lf.height > 10 else {
        print("✗ 读不到消息列表的位置。")
        return 1
    }
    guard let center = pickScrollPoint(list: list, frame: lf) else {
        print("✗ 消息列表被其他窗口完全挡住了，请把挡在上面的窗口挪开后重试。")
        return 1
    }
    let cal = Calendar.current
    let now = Date()

    var chatName = args.opts["name"] ?? ""
    if chatName.isEmpty, source.name == "history", let m = regexFirst("[\"“「](.+)[\"”」]", windowTitle) {
        chatName = m.groups[1]
    }
    if chatName.isEmpty { chatName = detectChatName(appEl) ?? "chat" }

    let outDir = args.opts["out"] ?? "output"
    let maxMessages = args.int("max-messages")
    if args.opts["max-messages"] != nil && (maxMessages ?? 0) <= 0 {
        print("✗ --max-messages 应为正整数")
        return 1
    }
    var sinceDate: Date?
    if let s = args.opts["since"] {
        guard let p = parseTimeLabel(s, now: now, calendar: cal) else {
            print("✗ --since 的日期格式应为 yyyy-MM-dd")
            return 1
        }
        sinceDate = p.date
    }
    // 每一步滚动的距离（点）。从小半屏起步，按相邻两屏的重叠情况自动调整，最多大半屏
    let minStep = 20
    var step = max(minStep, args.int("step") ?? Int(lf.height * 0.3))
    let maxStep = max(step, args.int("max-step") ?? Int(lf.height * 0.7))
    let delay = useconds_t(max(0.03, args.double("delay") ?? 0.15) * 1_000_000)
    let idleLimit = max(3, args.int("idle-limit") ?? 15)

    var updateBase: UpdateBase?
    switch resolveUpdateBase(args, outDir: outDir, chatName: chatName) {
    case .none:
        break
    case .base(let b):
        updateBase = b
    case .failed(let why):
        print("✗ " + why)
        return 1
    }
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let base = outDir + "/" + sanitizeFileName(chatName) + partSuffix(args, now: now)
    let partialPath = base + ".partial.jsonl"

    // 发送人识别：靠截图识别「聊天记录」窗口每行的昵称，需要屏幕录制权限
    var resolver: SenderResolver?
    if source.name == "history" && !args.flags.contains("no-sender") {
        if CGPreflightScreenCaptureAccess() {
            resolver = SenderResolver()
        } else {
            print("提示：没有「屏幕录制」权限，无法识别发送人，sender 将全部为 unknown。")
        }
    }
    let ownName = args.opts["me-name"] ?? detectOwnNickname(appEl) ?? updateBase?.ownName

    print("会话：\(chatName)")
    printUpdateBase(updateBase, chatName: chatName, calendar: cal)
    print("数据来源：" + (source.name == "history" ? "「聊天记录」窗口（逐条精确时间）" : "主聊天窗口（时间为近似值）"))
    print("发送人识别：" + (resolver != nil ? "开启（自己的昵称：\(ownName ?? "未知，可用 --me-name 指定")）" : "关闭"))
    print("3 秒后开始。导出期间请不要动鼠标、键盘和微信窗口；按 Ctrl+C 可提前结束并保存已采集部分。")
    sleep(3)
    signal(SIGINT) { _ in gInterrupted = 1 }

    CGWarpMouseCursorPosition(center)
    usleep(200_000)
    let olderSign = detectOlderSign(list, center: center, newestFirst: source.newestFirst)
    if !args.flags.contains("from-current") {
        scrollToNewest(list, center: center, olderSign: olderSign, newestFirst: source.newestFirst)
    }

    /// 读取当前可见的行（旧→新）；开启发送人识别时，同时截一张与这些行位置对应的图。
    func snapshot() -> (rows: [Row], cap: Capture?) {
        if resolver != nil, let s = stableCapture(list, listFrame: lf) {
            return (chronological(s.rows, source), s.cap)
        }
        return (chronological(readRows(list), source), nil)
    }

    let firstSnap = snapshot()
    var acc = firstSnap.rows
    if acc.isEmpty {
        print("✗ 消息列表里没有读到任何内容。可运行 probe 查看结构。")
        return 1
    }

    /// 给当前可见、还没识别过发送人的行做识别。vis[k] 对应 acc[offset + k]，k < count。
    func resolveSenders(_ vis: [Row], _ cap: Capture?, offset: Int, count: Int) {
        guard let rs = resolver, let cap = cap else { return }
        for k in 0..<count where !acc[offset + k].senderSeen && !acc[offset + k].isGap {
            guard let f = vis[k].frame, let name = rs.resolve(cap, rowFrame: f, listFrame: lf) else { continue }
            acc[offset + k].senderName = name
            acc[offset + k].senderSeen = true
        }
    }
    resolveSenders(firstSnap.rows, firstSnap.cap, offset: 0, count: acc.count)

    var idle = 0
    var gaps = 0
    var retries = 0
    var emptyReads = 0
    var jumps = 0
    var steps = 0
    var rewinds = 0
    var holdGrowth = 0
    var complete = false
    var stopReason = ""
    var limitReached = false
    let started = Date()
    var lastReport = Date()
    var lastCheckpoint = Date()
    var updateStop = updateBase.map { UpdateStop(anchor: $0.anchor, need: kUpdateOverlap + 3) }
    // 识别发送人时每一行都要完整露过面，所以相邻两屏要留更多重叠
    let growAbove = resolver != nil ? 0.8 : 0.75
    let shrinkBelow = resolver != nil ? 0.5 : 0.4

    while true {
        if gInterrupted != 0 {
            stopReason = "用户中断"
            break
        }
        postScroll(at: center, pixels: olderSign * step)
        steps += 1
        usleep(delay + (idle > 3 ? 200_000 : 0))
        let snap = snapshot()
        let vis = snap.rows
        if vis.isEmpty {
            emptyReads += 1
            if emptyReads > 8 {
                stopReason = "消息列表读不到内容（窗口可能被关闭）"
                break
            }
            usleep(300_000)
            continue
        }
        emptyReads = 0
        let before = acc.count
        let r = mergeOlder(&acc, vis)
        if r.gap {
            if retries < 8 {
                // 这一步滚得太多，和已采集的内容接不上：退回去，减小步长重试
                postScroll(at: center, pixels: -olderSign * step)
                usleep(delay + 250_000)
                step = max(minStep, step / 2)
                holdGrowth = 10
                retries += 1
                continue
            }
            acc.insert(Row(text: "", isGap: true), at: 0)
            acc.insert(contentsOf: vis, at: 0)
            resolveSenders(vis, snap.cap, offset: 0, count: vis.count)
            gaps += 1
            retries = 0
            idle = 0
            continue
        }

        let aligned = r.jumped ? r.overlap : vis.count
        resolveSenders(vis, snap.cap, offset: r.offset, count: aligned)
        if resolver != nil {
            // 已经滚出视野、却还没识别发送人的行（它露面时顶部被列表边缘挡住了）：
            // 小步往回滚，直到这些行重新完整露面并识别出来，然后减小步长继续
            let beyond = r.offset + aligned
            let end = min(acc.count, beyond + 40)
            func missed() -> Bool {
                return beyond < end && acc[beyond..<end].contains(where: { !$0.senderSeen && !$0.isGap })
            }
            if missed() {
                let back = max(minStep, Int(lf.height * 0.3))
                for _ in 0..<15 where missed() {
                    postScroll(at: center, pixels: -olderSign * back)
                    usleep(delay + 150_000)
                    let s = snapshot()
                    let m = mergeOlder(&acc, s.rows)
                    if !m.gap { resolveSenders(s.rows, s.cap, offset: m.offset, count: m.jumped ? m.overlap : s.rows.count) }
                }
                // 往回滚了这么多还是不行：放弃这几行的发送人（导出结果里是 unknown）
                for i in beyond..<end where !acc[i].isGap { acc[i].senderSeen = true }
                rewinds += 1
                step = max(minStep, step / 2)
                holdGrowth = 10
                continue
            }
        }

        if r.jumped {
            jumps += 1
            if jumps > 2000 {
                stopReason = "视图反复跳回已采集区域"
                break
            }
        } else if r.added == 0 {
            idle += 1
            if idle >= idleLimit {
                // 真到头时，最早那一行应当完整显示在列表范围内；如果它被列表边缘截断，说明滚动根本没生效
                let oldest = vis.first?.frame
                let clipped = oldest.map { source.newestFirst ? $0.maxY > lf.maxY + 2 : $0.minY < lf.minY - 2 } ?? false
                complete = !clipped
                stopReason = clipped ? "滚动没有生效，只采集到当前可见的部分（列表可能被挡住，或鼠标被移开了）" : "已到最早一条"
                break
            }
        } else {
            idle = 0
            retries = 0
            if holdGrowth > 0 { holdGrowth -= 1 }
            let ratio = Double(r.overlap) / Double(vis.count)
            if ratio > growAbove, step < maxStep, holdGrowth == 0 {
                step = min(maxStep, step * 3 / 2)
            } else if ratio < shrinkBelow, step > minStep {
                step = max(minStep, step * 2 / 3)
            }
            if let since = sinceDate {
                let reached = acc[0..<(acc.count - before)].contains { row in
                    let t = source.inlineTime ? splitInlineTime(row.text, now: now, calendar: cal).time
                                              : parseTimeLabel(row.text, now: now, calendar: cal)
                    guard let p = t, p.hasTime else { return false }
                    return p.date < since
                }
                if reached {
                    stopReason = "已到 --since 指定的日期"
                    limitReached = true
                    break
                }
            }
            if let m = maxMessages, acc.count >= m + 10 {
                stopReason = "已达到 --max-messages"
                limitReached = true
                break
            }
            if updateStop != nil {
                // 增量：数新采到的行里有多少条比上次备份的末尾更早
                for row in acc[0..<(acc.count - before)] {
                    let t = source.inlineTime ? splitInlineTime(row.text, now: now, calendar: cal).time
                                              : parseTimeLabel(row.text, now: now, calendar: cal)
                    if let p = t, p.hasTime { updateStop!.see(p.date) }
                }
                if updateStop!.reached {
                    stopReason = "已到上次备份的位置"
                    limitReached = true
                    break
                }
            }
        }
        if Date().timeIntervalSince(lastReport) > 2 {
            lastReport = Date()
            print("  已采集 \(acc.count) 行，步长 \(step)，用时 \(Int(Date().timeIntervalSince(started))) 秒")
        }
        if Date().timeIntervalSince(lastCheckpoint) > 20 {
            lastCheckpoint = Date()
            writePartial(acc, to: partialPath)
        }
    }

    let msgs = buildMessages(rows: acc, source: source, now: now, calendar: cal,
                             chatName: chatName, ownName: ownName)
    var extra: [String] = []
    if let rs = resolver {
        if rewinds > 0 { extra.append("为补识别发送人往回滚动了 \(rewinds) 次") }
        if rs.avatarFallbacks > 0 { extra.append("有 \(rs.avatarFallbacks) 行昵称识别不出文字，改按头像区分（记为「未识别昵称N」）") }
    }
    var stats = ExportStats(complete: complete, gaps: gaps, steps: steps, started: started, stopReason: stopReason,
                            sourceLabel: "WeChat for Mac UI (Accessibility API), " + source.name, showSenders: resolver != nil, extra: extra)
    stats.limitReached = limitReached
    if let b = updateBase {
        return finishUpdate(msgs: msgs, base: b, reachedBase: complete || (updateStop?.reached ?? false), stats: stats, chatName: chatName,
                            outBase: base, now: now, calendar: cal, partialPath: partialPath, savePartial: { writePartial(acc, to: partialPath) })
    }
    return finishExport(msgs: msgs, stats: stats, chatName: chatName, base: base, now: now, calendar: cal,
                        maxMessages: maxMessages, sinceDate: sinceDate, savePartial: { writePartial(acc, to: partialPath) })
}

/// 导出收尾：筛选、写文件、打印汇总。两种采集方式共用。
struct ExportStats {
    var complete: Bool
    var gaps: Int
    var steps: Int
    var started: Date
    var stopReason: String
    var sourceLabel: String
    var showSenders: Bool
    var extra: [String] = []     // 追加在汇总后面的说明
    var quiet = false            // 不打印汇总（自测用）
    var limitReached = false     // 是按 --max-messages / --since 停下的：没采到最早一条也算正常结束
    var metaExtra: [(String, String)] = []   // 追加在 JSON 元数据后面的项（值是已经写成 JSON 的文本）；增量备份用
}

func exportPaths(base: String, date: Date) -> (csv: String, json: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyyMMdd"
    let stamp = f.string(from: date)
    return ("\(base)_\(stamp).csv", "\(base)_\(stamp).json")
}

func exportMeta(chatName: String, now: Date, calendar cal: Calendar, stats: ExportStats, count: Int) -> [(String, String)] {
    return [
        ("chat", jsonString(chatName)),
        ("exported_at", jsonString(isoString(now, cal))),
        ("source", jsonString(stats.sourceLabel)),
        ("complete", stats.complete ? "true" : "false"),
        ("gaps", String(stats.gaps)),
        ("message_count", String(count)),
    ] + stats.metaExtra
}

/// 消息由 feed 按旧→新逐条给出（不要求全在内存里）；filter 必须已经数过一遍并 seal。
/// onSuccess 在两个文件都写好之后调用；onFailure 在写失败时调用，返回一句说明（已采集的内容保存在哪）。
func finishExport(filter: ExportFilter, stats: ExportStats, chatName: String, csvPath: String, jsonPath: String,
                  now: Date, calendar cal: Calendar, onSuccess: () -> Void, onFailure: () -> String,
                  feed: (_ emit: (Message) throws -> Void) throws -> Void) -> Int32 {
    let meta = exportMeta(chatName: chatName, now: now, calendar: cal, stats: stats, count: filter.kept)
    let sink: ExportSink
    do {
        sink = try ExportSink(csvPath: csvPath, jsonPath: jsonPath, meta: meta, withConf: filter.withConf)
        do {
            try feed { m in
                if let out = filter.admit(m) { try sink.write(out) }
            }
            try sink.commit()
        } catch {
            sink.abort()
            throw error
        }
    } catch {
        print("✗ 写入输出文件失败：\(error.localizedDescription)（\(onFailure())）")
        return 1
    }
    onSuccess()
    let code: Int32 = stats.complete || stats.limitReached ? 0 : 3
    if stats.quiet { return code }

    // 汇总与自检
    func fmt(_ d: [String: Int]) -> String {
        return d.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: "，")
    }
    print("\n结束：\(stats.stopReason)（滚动 \(stats.steps) 次，用时 \(Int(Date().timeIntervalSince(stats.started))) 秒）")
    print("  消息 \(sink.count) 条；类型：\(fmt(sink.byType))；发送人：\(fmt(sink.bySender))")
    print("  带时间 \(sink.dated) 条，时间逆序 \(sink.inversions) 处，缺口 \(stats.gaps) 处")
    if !sink.firstTime.isEmpty {
        print("  时间范围：\(sink.firstTime) ～ \(sink.lastTime)")
    }
    if stats.showSenders {
        let names = sink.byName.sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.key < $1.key }
            .map { "「\($0.key)」→ \($0.value.sender)，\($0.value.count) 条" }
        print("  发送人昵称：" + (names.isEmpty ? "（没有识别到）" : names.prefix(30).joined(separator: "；")))
        if sink.unknown > 0 { print("  ⚠ 有 \(sink.unknown) 条消息没能识别发送人") }
    }
    for line in stats.extra { print("  " + line) }
    print("  CSV : \(csvPath)")
    print("  JSON: \(jsonPath)")
    return code
}

/// 消息已经全在内存里时的入口（直接读界面模式）。
func finishExport(msgs all: [Message], stats: ExportStats, chatName: String, base: String, now: Date, calendar cal: Calendar,
                  maxMessages: Int?, sinceDate: Date?, paths given: (csv: String, json: String)? = nil, indexOffset: Int = 0,
                  savePartial: () -> Void) -> Int32 {
    let filter = ExportFilter(since: sinceDate, maxMessages: maxMessages)
    for m in all { filter.count(date: m.date, hasConf: m.conf != nil) }
    filter.indexOffset = indexOffset
    filter.seal()
    let paths = given ?? exportPaths(base: base, date: now)
    let partialPath = base + ".partial.jsonl"
    return finishExport(filter: filter, stats: stats, chatName: chatName, csvPath: paths.csv, jsonPath: paths.json, now: now, calendar: cal,
                        onSuccess: { try? FileManager.default.removeItem(atPath: partialPath) },
                        onFailure: {
                            savePartial()
                            return "已保存 \(partialPath)"
                        },
                        feed: { emit in
                            for m in all { try emit(m) }
                        })
}

// MARK: - 采集循环（截图识别模式）
//
// 一步：往更早的方向滚一段 → 截图 → 和上一张截图比出滚了多少（registerShift）→ 取走新露出来的内容。
// 这里要处理两件容易出错的事：
//   1. 滚不动了，是真的到了最早一条，还是微信正忙（在加载更早的一批消息、图片）没顾上响应？
//      连着几步滚不动之后，往回滚一小段再滚回来：往回能动，说明滚轮事件送得到、微信在响应；
//      滚回原处后仍然滚不下去，这样确认两轮才算到头。往回滚也没反应就等一会儿，一直没反应则停下，不算到头。
//      滚不动的时候只用小步子试探：微信忙完之后会把攒着的滚动一次做完，步子小才不会一下滚过头。
//   2. 和上一张截图接不上（图片加载完把版面撑高了，或者一下滚过了头）：
//      先按文字对位——这一帧里的文字行和刚采到的文字行逐行比，对上了就知道这一帧在长图里的位置，不重不漏地接着取；
//      对不上再往回滚着找；都不行才记一个缺口、从当前画面重新开始。

/// 采集循环操作的「屏幕」。真实运行时是微信的「聊天记录」窗口，自测时是一张合成的长图。
struct ListScreen {
    var scroll: (_ points: Int) -> Void           // 滚动列表：正数往更早的方向，负数往回
    var grab: () -> (Capture, FrameScan)?         // 截一张稳定的图
    var blocked: () -> Bool                       // 窗口被挡住或被关闭
    var pause: (_ seconds: Double) -> Void
    var interrupted: () -> Bool
    var grabInfo: () -> String = { "" }           // 最近一次截图的说明（--trace-steps 用）
}

/// 滚动之后列表有没有动（prev 是滚动前的截图，cur 是滚动后的）。
/// 画面里有动图（动画表情、GIF）时，它占的那些像素行每张截图都不一样，所以不能要求两张截图逐行相同——
/// 那样列表停住了也会一直被当成「还在动」。一直在变的行 grab 已经标出来，其余的行按帧间配准判断：位移为 0 就是没动。
/// 配准不出来通常是滚过了一整屏（两张图没有共同的内容）；只有画面里有动图时才可能是「其实没动，只是能比的行太少」，
/// 这时用 sameDates 比两张图里读到的日期（要做文字识别，所以只在这种情况下才调）。
func listStayedPut(prev: FrameScan, cur: FrameScan, sameDates: () -> Bool) -> Bool {
    guard prev.height == cur.height else { return false }
    if prev.sig == cur.sig { return true }
    if let m = registerShift(prev: prev, cur: cur, expected: nil) { return m.shift == 0 }
    guard cur.volatile.contains(true) || prev.volatile.contains(true) else { return false }
    return sameDates()
}

/// 两帧里的日期行是不是同样的文字、在同样的位置（差 3 点以内）。
func sameDateLines(_ a: [OCRLine], _ b: [OCRLine]) -> Bool {
    guard !a.isEmpty, a.count == b.count else { return false }
    let x = a.sorted { $0.box.minY < $1.box.minY }, y = b.sorted { $0.box.minY < $1.box.minY }
    return zip(x, y).allSatisfy { $0.text == $1.text && abs($0.box.minY - $1.box.minY) <= 3 }
}

let kToNewestLimit = 4000       // 回到最新一条最多滚多少次（每次几屏）
let kToNewestWatch = 8          // 每滚这么多次核对一次日期（兜底）

/// 回到最新一条（列表顶部）：往更新的方向一次滚几屏（fastNewer），连着两次没动就是到顶了。
/// dateLines 给出一帧里的日期行。兜底：每滚 kToNewestWatch 次核对一次日期，连着两次核对日期行都原样没变
/// （同样的文字、同样的位置）也算到顶——列表真在动的话，隔了几十屏不可能还是这样。byDates 表示是靠这条兜底停下的。
func scrollToNewest(cap: Capture, scan: FrameScan, screen: ListScreen, fastNewer: () -> Void,
                    dateLines: (Capture, FrameScan) -> [OCRLine], note: (Int) -> Void = { _ in })
    -> (cap: Capture, scan: FrameScan, jumps: Int, byDates: Bool) {
    var cur = (cap, scan)
    var still = 0, jumps = 0
    var watch: [OCRLine]? = nil
    var watchHits = 0
    var byDates = false
    while jumps < kToNewestLimit && !screen.interrupted() {
        let done: Bool = autoreleasepool {
            fastNewer()
            guard let next = screen.grab() else { return true }
            let same = listStayedPut(prev: cur.1, cur: next.1,
                                     sameDates: { sameDateLines(dateLines(cur.0, cur.1), dateLines(next.0, next.1)) })
            cur = next
            jumps += 1
            note(jumps)
            if same {
                still += 1
                return still >= 2
            }
            still = 0
            if jumps % kToNewestWatch == 0 {
                let now = dateLines(next.0, next.1)
                if let w = watch, sameDateLines(w, now) {
                    watchHits += 1
                    if watchHits >= 2 {
                        byDates = true
                        return true
                    }
                } else {
                    watchHits = 0
                }
                watch = now
            }
            return false
        }
        if done { break }
    }
    return (cur.0, cur.1, jumps, byDates)
}

/// export --continue 开始采集之前的定位结果。
struct ContinueSeek {
    var cap: Capture
    var scan: FrameScan
    var startNewest: Date? = nil   // 窗口原来的位置上最新一条消息的时间
    var jumps = 0                  // 快速往更早滚了几次
    var backed = 0                 // 之后往回滚了几次
    var found = false              // 看到了上次导出过的内容
    var stalled = false            // 快速滚的途中滚不动了（没滚到上次停下的位置）
}

/// export --continue 开始采集之前，把列表滚到「和上次导出最早的一段有重叠」的位置。只看日期，不取内容。
///   1. 画面比上次导出最早的那一段（anchor）新：快速往更早滚，直到画面里出现不比 anchor 新的消息。
///      窗口关掉重开过（回到了最新一条）时走这一步；窗口留在上次停下的位置时这一步什么也不做。
///   2. 往回（更新的方向）一屏一屏退，退到画面里出现上次导出过的内容（日期不早于 anchor），再多退两屏：
///      让这次采集的开头和上次导出最早的一段重叠，收尾时才能把两段对齐。
/// dates 给出一帧里读到的日期（从早到晚排好）；fastOlder 往更早的方向快速滚一大段，gentle 为 true 时只轻轻滚一下。
func seekContinueStart(anchor: Date, listHeight: Int, cap: Capture, scan: FrameScan, screen: ListScreen,
                       fastOlder: (_ gentle: Bool) -> Void, dates: (Capture, FrameScan) -> [Date],
                       note: (Date) -> Void = { _ in }) -> ContinueSeek {
    var seek = ContinueSeek(cap: cap, scan: scan)
    var ds = dates(cap, scan)
    seek.startNewest = ds.last
    var still = 0
    while !screen.interrupted() && seek.jumps < 20000 {
        // 画面里已经有不比 anchor 新的消息了：到了。能看到三个以上日期时看第二早的，一条日期识别错（错成很早）不至于提前停下
        if let probe = ds.count >= 3 ? ds[1] : ds.first, probe <= anchor.addingTimeInterval(60) { break }
        if let d = ds.first { note(d) }
        fastOlder(still > 0)
        guard let (c, s) = screen.grab() else { break }
        let before = ds
        let unchanged = listStayedPut(prev: seek.scan, cur: s, sameDates: { !before.isEmpty && dates(c, s) == before })
        seek.cap = c
        seek.scan = s
        if unchanged {
            // 没动：微信在加载更早的一批，或者已经到底。等一等再试；一直不动就交给采集循环去分辨
            still += 1
            if still >= kSeekStallLimit {
                seek.stalled = true
                break
            }
            screen.pause(min(1.5, 0.2 * Double(still)))
        } else {
            still = 0
            seek.jumps += 1
            ds = dates(c, s)
        }
    }
    var inside = 0        // 看到上次导出过的内容之后又退了几屏
    while seek.backed < kSeekBackLimit && !screen.interrupted() {
        let here = dates(seek.cap, seek.scan)
        if let d = here.last, d >= anchor {
            seek.found = true
            if inside >= 2 { break }
            inside += 1
        }
        screen.scroll(-Int(Double(listHeight) * 0.8))
        guard let (c, s) = screen.grab() else { break }
        let unchanged = listStayedPut(prev: seek.scan, cur: s, sameDates: { !here.isEmpty && dates(c, s) == here })
        seek.cap = c
        seek.scan = s
        if unchanged { break }      // 已经在列表顶部
        seek.backed += 1
    }
    return seek
}
let kSeekStallLimit = 25        // 快速滚时连着多少次没动就放弃（连同等待约 40 秒）
let kSeekBackLimit = 80         // 往回最多退多少屏

/// 画面接不上时按文字重新对位。frame 是当前这一帧里识别出的文字行（帧内坐标，点），recent 是最近采到的文字行（长图坐标）。
/// 同一行文字在两边的纵坐标之差，就是这一帧顶部在长图里的位置；把给出同一个答案的行归成一组，返回证据最足的那组的答案（点）。
/// - 每一行的分量按它有多独特来算：昵称每条消息都有、同一分钟的日期也会重复，这样的行在两边各出现 k 次，分量只有 1/k；
///   一组至少要有 3 行、分量合计不少于 2（相当于两行独一无二的文字），否则不算数。
/// - 内容有周期性（连着很多条一模一样的消息）时，同一批行会给出好几个答案：分不出高下就放弃。
/// - 版面变过（上方有图片加载完撑高了）时，会有两组涉及不同行的答案：取靠近采集前沿（长图里更靠下）的那组，
///   因为接下来要从前沿继续取。
func attachFrameByText(recent: [DocLine], frame: [OCRLine]) -> CGFloat? {
    func key(_ s: String) -> String { return String(s.filter { !$0.isWhitespace }) }
    var byText: [String: [Int]] = [:]
    for (i, r) in recent.enumerated() {
        let k = key(r.text)
        if k.count >= 2 { byText[k, default: []].append(i) }
    }
    let frameKeys = frame.map { key($0.text) }
    var inFrame: [String: Int] = [:]
    for k in frameKeys { inFrame[k, default: 0] += 1 }
    var cands: [(d: CGFloat, f: Int, ry: CGFloat, w: Double)] = []
    for (j, f) in frame.enumerated() {
        let k = frameKeys[j]
        guard k.count >= 2, let idx = byText[k] else { continue }
        let w = 1 / Double(max(idx.count, inFrame[k] ?? 1))
        for i in idx where abs(recent[i].x0 - f.box.minX) <= 8 {
            cands.append((d: recent[i].y0 - f.box.minY, f: j, ry: recent[i].y0, w: w))
        }
    }
    guard cands.count >= 3 else { return nil }
    cands.sort { $0.d < $1.d }
    struct Group {
        var d: CGFloat = 0          // 这一组给出的位置（中位数）
        var lines: Set<Int> = []    // 涉及的帧内文字行
        var score = 0.0             // 这些行的分量合计
        var reach: CGFloat = 0      // 对上的文字行在长图里最靠下到哪里
    }
    var all: [Group] = []
    var start = 0
    for i in 1...cands.count {
        if i < cands.count && cands[i].d - cands[i - 1].d <= 2 { continue }
        var g = Group()
        g.d = cands[(start + i) / 2].d
        for c in cands[start..<i] {
            if g.lines.insert(c.f).inserted { g.score += c.w }
            g.reach = max(g.reach, c.ry)
        }
        all.append(g)
        start = i
    }
    let solid = all.filter { $0.lines.count >= 3 && $0.score >= 2 }
    guard let best = solid.max(by: { $0.score < $1.score }) else { return nil }
    var pick = best
    for g in all where g.d != best.d {
        let shared = g.lines.intersection(best.lines).count
        if shared * 2 >= g.lines.count {
            // 同一批行给出了另一个位置：内容有周期性。证据差不多一样足就分不出来
            if g.score >= best.score * 0.7 { return nil }
        } else if g.lines.count >= 3 && g.score >= 2 && g.reach > pick.reach + 12 {
            pick = g
        }
    }
    return pick.d
}

// 滚不动时试探用的步长（点）。步子要小：微信正忙的话，这些滚动会攒着等它忙完一起生效，加起来不能超过一屏，否则就滚过头了；
// 每次不一样：避免周期性内容恰好滚了整数个周期
let kIdleProbes = [20, 28, 24, 32, 22, 30, 26, 34]
let kEndConfirmRounds = 2          // 判定到头之前，来回滚着确认几轮
let kEndRetryIdle = 3              // 每一轮滚回原处之后，再有几步滚不动就算这一轮确认了
let kUnresponsiveWait = 30.0       // 往回滚也没反应时最多等多少秒
let kBackSearchSteps = 5           // 画面接不上、文字也对不上时，最多往回找几次（每次小半屏）
let kNoResponseReason = "滚动没有反应：微信可能正忙（在加载更早的消息或图片），或者「聊天记录」窗口收不到滚轮事件"

final class OcrCaptureLoop {
    static let writeFailed = "进度文件写不进去（磁盘可能满了）"

    let col: OcrCollector
    let flusher: JournalFlusher
    let screen: ListScreen
    let scale: CGFloat
    let hPt: CGFloat                     // 列表区域的高度（点）
    let bg: (Int, Int, Int)
    var idleLimit = 8
    var stepCap: CGFloat?                // 每一步最多滚动多少点（默认大半屏）
    var maxMessages: Int?
    var sinceDate: Date?
    var updateStop: UpdateStop?
    var single = false                   // 整个列表只有一屏
    var trace = false
    var onProgress: ((OcrCaptureLoop) -> Void)?
    var oldest: Date?                    // 见过的最早的日期（由 col.onNewLine 更新）

    private(set) var cap: Capture
    private(set) var scan: FrameScan
    private(set) var steps = 0
    private(set) var lowMatches = 0
    private(set) var textJoins = 0       // 画面接不上、按文字对位接上的次数
    private(set) var backSearches = 0    // 其中往回滚了才找到接点的次数
    private(set) var resumed = 0         // 连着几步滚不动、来回滚动确认后发现后面还有内容的次数
    private(set) var complete = false
    private(set) var limitReached = false
    private(set) var stopReason = ""
    private var idle = 0
    private var failures = 0
    private var restarts = 0             // 连续多少次「接不上、记缺口、重新开始」
    private var shrink: CGFloat = 1
    private var lastBottom = Int.min     // 上一次来回滚动确认时所在的位置
    private var bottomVisits = 0

    init(col: OcrCollector, flusher: JournalFlusher, screen: ListScreen, scale: CGFloat, bg: (Int, Int, Int), cap: Capture, scan: FrameScan) {
        self.col = col
        self.flusher = flusher
        self.screen = screen
        self.scale = scale
        self.bg = bg
        self.cap = cap
        self.scan = scan
        hPt = CGFloat(scan.height) / scale
    }

    /// 采集到该停为止。结束后看 complete / limitReached / stopReason。
    /// 每一步都包在 autoreleasepool 里：截图、文字识别会产生大量临时对象，不及时释放的话会一直积到进程退出。
    func run() {
        if autoreleasepool(invoking: take) {
            while autoreleasepool(invoking: step) {}
        }
        if complete {
            autoreleasepool { col.ingest(cap, scan, bg: bg, final: true) }
        }
    }

    /// 滚动 req 点后画面预计移动多少像素行（按微信的实际表现估的，只用来在几个都对得上的位移里挑一个）。
    private func expectedShift(_ req: Int) -> Int {
        let a = abs(req)
        let pt = a >= 100 ? a + 50 : a * 3 / 2
        return (req < 0 ? -1 : 1) * Int(CGFloat(pt) * scale)
    }

    /// 取走当前这一帧的新内容，并把已经确定的消息写进进度文件。写不进去时返回 false。
    private func take() -> Bool {
        col.ingest(cap, scan, bg: bg, final: false)
        if flusher.flush(all: false, steps: steps, oldest: oldest, lowMatches: lowMatches) { return true }
        stopReason = OcrCaptureLoop.writeFailed
        return false
    }

    /// 采用一帧：按位移更新位置，取走新内容。
    private func accept(_ c: Capture, _ s: FrameScan, shift: Int) -> Bool {
        col.docTopPx += shift
        cap = c
        scan = s
        return take()
    }

    /// 截图并和当前帧比对。第一次接不上时稍等再比一次（画面可能还没停稳）。截图失败返回 nil。
    private func look(expected: Int) -> (cap: Capture, scan: FrameScan, match: ShiftMatch?)? {
        guard var (c, s) = screen.grab() else {
            stopReason = "截图失败"
            return nil
        }
        var m = registerShift(prev: scan, cur: s, expected: expected)
        if m == nil {
            screen.pause(0.5)
            if let g = screen.grab() {
                (c, s) = g
                m = registerShift(prev: scan, cur: s, expected: expected)
            }
        }
        return (c, s, m)
    }

    private func traceStep(_ req: Int, _ m: ShiftMatch?) {
        guard trace else { return }
        let got = m.map { "位移 \($0.shift) 像素行，吻合 \(Int($0.ratio * 100))%，有效行 \($0.informative)" } ?? "接不上"
        print("    [第 \(steps) 步] 请求 \(req) 点，\(screen.grabInfo())；\(got)；idle=\(idle) failures=\(failures)")
    }

    /// 该停的外部原因（中断、窗口被挡）。有的话写进 stopReason 并返回 true。
    private func mustStop() -> Bool {
        if screen.interrupted() {
            stopReason = "用户中断"
            return true
        }
        if screen.blocked() {
            stopReason = "「聊天记录」窗口被挡住或被关闭"
            return true
        }
        return false
    }

    /// 采集循环的一步。返回 false 表示该停了（原因在 stopReason 里）。
    private func step() -> Bool {
        if screen.interrupted() {
            stopReason = "用户中断"
            return false
        }
        if single {
            complete = true
            stopReason = "列表只有一屏"
            return false
        }
        if let m = maxMessages, col.avatarTotal >= m + 2 {
            stopReason = "已达到 --max-messages"
            limitReached = true
            return false
        }
        if let s = sinceDate, let o = oldest, o < s {
            stopReason = "已到 --since 指定的日期"
            limitReached = true
            return false
        }
        if let u = updateStop, u.reached {
            stopReason = "已到上次备份的位置"
            limitReached = true
            return false
        }
        if mustStop() { return false }
        // 每一步最多滚大半屏，并且保证上一帧取到的位置还留在画面里
        var target = max(40, min(hPt * 0.7, CGFloat(col.lastCutLocal) / scale - 30, hPt - 120) * shrink)
        if let c = stepCap { target = max(40, min(target, c)) }
        var req = max(20, Int(target) - 50)
        // 上一步没动：换成小步子试探
        if idle > 0 { req = min(req, kIdleProbes[(idle - 1) % kIdleProbes.count]) }
        screen.scroll(req)
        steps += 1
        guard let got = look(expected: expectedShift(req)) else { return false }
        traceStep(req, got.match)
        guard let match = got.match else { return recoverLost(got.cap, got.scan, undo: req) }
        if match.shift == 0 {
            idle += 1
            if idle < idleLimit {
                screen.pause(min(1.5, 0.2 * Double(idle)))
                return true
            }
            return confirmEnd()
        }
        if match.ratio < 0.9 { lowMatches += 1 }
        idle = 0
        failures = 0
        restarts = 0
        shrink = min(1, shrink * 1.5)
        guard accept(got.cap, got.scan, shift: match.shift) else { return false }
        onProgress?(self)
        return true
    }

    /// 连着 idleLimit 步滚不动之后：来回滚着确认是不是真的到头了。
    /// 返回 true 表示列表又动了，接着采；返回 false 表示该停了（到头时 complete 为 true）。
    private func confirmEnd() -> Bool {
        let bottom = col.docTopPx
        // 在同一个位置已经确认过几回（每回都因为画面接不上而没有结论）：不再折腾，按到头算
        if bottom <= lastBottom + 2 {
            bottomVisits += 1
        } else {
            bottomVisits = 1
            lastBottom = bottom
        }
        if bottomVisits > 3 {
            complete = true
            stopReason = "已到最早一条"
            return false
        }
        func moved() -> Bool {
            // 越过了刚才停住的位置：后面还有更早的消息
            guard col.docTopPx > bottom + 2 else { return false }
            idle = 0
            resumed += 1
            return true
        }
        for round in 1...kEndConfirmRounds {
            // 往回滚一小段
            let back = -max(60, Int(hPt * (round == 1 ? 0.25 : 0.5)))
            screen.scroll(back)
            steps += 1
            guard var got = look(expected: expectedShift(back)) else { return false }
            // 没反应就等着，看画面变没变；每隔几秒再往回滚一次（微信忙的时候收到的滚动可能直接被丢掉）
            var waited = 0
            while let m = got.match, m.shift == 0, Double(waited) < kUnresponsiveWait {
                if mustStop() { return false }
                screen.pause(1)
                waited += 1
                if waited % 5 == 0 {
                    screen.scroll(back)
                    steps += 1
                }
                guard let again = look(expected: expectedShift(back)) else { return false }
                got = again
            }
            traceStep(back, got.match)
            guard let m = got.match else { return recoverLost(got.cap, got.scan, undo: nil) }
            if m.shift == 0 {
                stopReason = kNoResponseReason
                return false
            }
            guard accept(got.cap, got.scan, shift: m.shift) else { return false }
            if moved() { return true }      // 反而往更早的方向动了：之前发出的滚动现在才生效（微信刚才在忙）
            // 滚回刚才的位置，再往下试几次
            var stuck = 0
            var tries = 0
            while stuck < kEndRetryIdle && tries < 16 {
                if mustStop() { return false }
                tries += 1
                var req = kIdleProbes[tries % kIdleProbes.count]
                let dist = Int(CGFloat(bottom - col.docTopPx) / scale)
                if dist > 2 { req = (dist >= 150 ? dist - 50 : max(20, dist * 2 / 3)) + 20 }
                screen.scroll(req)
                steps += 1
                guard let g = look(expected: expectedShift(req)) else { return false }
                traceStep(req, g.match)
                guard let mm = g.match else { return recoverLost(g.cap, g.scan, undo: nil) }
                if mm.shift == 0 {
                    stuck += 1
                    screen.pause(0.3 * Double(stuck))
                    continue
                }
                stuck = 0
                guard accept(g.cap, g.scan, shift: mm.shift) else { return false }
                if moved() { return true }
            }
            if col.docTopPx < bottom - 2 {
                // 往回能滚，却滚不回刚才的位置
                stopReason = kNoResponseReason
                return false
            }
        }
        complete = true
        stopReason = "已到最早一条"
        return false
    }

    /// 按文字把一帧接回长图。接上了就把它作为当前帧。
    private func attachByText(_ c: Capture, _ s: FrameScan) -> Bool {
        guard let top = attachFrameByText(recent: col.recentLines, frame: col.readFrame(c, s)) else { return false }
        col.docTopPx = Int((top * scale).rounded())
        cap = c
        scan = s
        textJoins += 1
        failures = 0
        restarts = 0
        idle = 0
        return true
    }

    /// 和上一帧接不上时的处理。undo 是刚才那一步滚动的量（退回去重试用；没有可退的就给 nil）。
    private func recoverLost(_ c: Capture, _ s: FrameScan, undo: Int?) -> Bool {
        // 1. 按文字对位
        if attachByText(c, s) { return take() }
        failures += 1
        if let req = undo, failures <= 3 {
            // 2. 退回去，下一步滚得短一些（重叠多了更容易接上）
            screen.scroll(-req)
            if let (c3, s3) = screen.grab(), let back = registerShift(prev: scan, cur: s3, expected: 0) {
                col.docTopPx += back.shift
                cap = c3
                scan = s3
                shrink = max(0.2, shrink * 0.5)
                return true
            }
        }
        // 3. 可能是一下滚过了头：往回滚着找，每次都按文字对位
        let d = Int(hPt * 0.45)
        var backed = 0
        for _ in 0..<kBackSearchSteps {
            if mustStop() { return false }
            screen.scroll(-d)
            steps += 1
            backed += 1
            guard let (cb, sb) = screen.grab() else { break }
            if attachByText(cb, sb) {
                backSearches += 1
                return take()
            }
        }
        // 4. 实在接不上：记一个缺口，从（大致）原来的画面重新开始。
        //    连着几次都是这样（画面一直在变，怎么都对不上）就停下，不能没完没了地记缺口
        restarts += 1
        if restarts > 3 {
            stopReason = "连续多步都和上一张截图接不上（画面一直在变），无法继续"
            return false
        }
        for _ in 0..<backed { screen.scroll(d) }
        guard let (c4, s4) = screen.grab() else {
            stopReason = "截图失败"
            return false
        }
        col.restartAfterGap(s4)
        cap = c4
        scan = s4
        failures = 0
        shrink = 1
        idle = 0
        return take()
    }
}

/// 截图识别模式的导出：对「聊天记录」窗口一边滚动一边截图，用系统文字识别读出发送人、时间和正文。
func runExportOCR(_ args: Args, app: NSRunningApplication, appEl: AXUIElement, hidden: Bool) -> Int32 {
    guard CGPreflightScreenCaptureAccess() else {
        print("✗ 截图识别模式需要「屏幕与系统音频录制」权限：系统设置 → 隐私与安全性 → 屏幕与系统音频录制，打开运行本脚本的终端 App 后重试。")
        return 2
    }
    var found = findHistoryWindowOnScreen(pid: app.processIdentifier)
    if found == nil && !hidden {
        _ = openHistoryList(appEl)
        usleep(900_000)
        found = findHistoryWindowOnScreen(pid: app.processIdentifier)
    }
    guard var win = found else {
        print("""
        ✗ 没找到「聊天记录」窗口。
          请在微信里打开要导出的会话，点开它的「聊天记录」窗口（聊天窗口右上角的图标），然后重新运行。
        """)
        return 1
    }
    for w in axWindows(appEl) where (axStr(w, "AXTitle") ?? "") == win.title {
        AXUIElementPerformAction(w, "AXRaise" as CFString)
    }
    usleep(500_000)
    win = findHistoryWindowOnScreen(pid: app.processIdentifier) ?? win
    let listHeight = win.rect.height - kOcrListTop
    guard listHeight >= 200 else {
        print("✗ 「聊天记录」窗口太矮了，请把它拉高一些再重试。")
        return 1
    }
    let inList = CGPoint(x: win.rect.midX, y: win.rect.minY + kOcrListTop + listHeight / 2)
    let outside = CGPoint(x: win.rect.midX, y: win.rect.minY + 20)
    guard topWindowID(at: inList) == win.id else {
        print("✗ 「聊天记录」窗口被别的窗口挡住了，请把挡在上面的窗口挪开后重试。")
        return 1
    }

    let cal = Calendar.current
    let now = Date()
    var chatName = args.opts["name"] ?? ""
    if chatName.isEmpty, let m = regexFirst("[\"“「](.+)[\"”」]", win.title) { chatName = m.groups[1] }
    if chatName.isEmpty { chatName = "chat" }
    let outDir = args.opts["out"] ?? "output"
    let maxMessages = args.int("max-messages")
    if args.opts["max-messages"] != nil && (maxMessages ?? 0) <= 0 {
        print("✗ --max-messages 应为正整数")
        return 1
    }
    var sinceDate: Date?
    if let s = args.opts["since"] {
        guard let p = parseTimeLabel(s, now: now, calendar: cal) else {
            print("✗ --since 的日期格式应为 yyyy-MM-dd")
            return 1
        }
        sinceDate = p.date
    }
    let delay = useconds_t(max(0.03, args.double("delay") ?? 0.15) * 1_000_000)
    let idleLimit = max(3, args.int("idle-limit") ?? 8)
    var updateBase: UpdateBase?
    switch resolveUpdateBase(args, outDir: outDir, chatName: chatName) {
    case .none:
        break
    case .base(let b):
        updateBase = b
    case .failed(let why):
        print("✗ " + why)
        return 1
    }
    var continueBase: ContinueBase?
    switch resolveContinueBase(args, outDir: outDir, chatName: chatName) {
    case .none:
        break
    case .base(let b):
        continueBase = b
    case .failed(let why):
        print("✗ " + why)
        return 1
    }
    // 增量、接着采时没给 --me-name 就沿用上次导出里自己的昵称：新采到的部分可能只有一个人说话，靠两个昵称互相排除的办法用不上
    let ownName = args.opts["me-name"] ?? updateBase?.ownName ?? continueBase?.ownName
    let stepCap = args.int("max-step").map { CGFloat($0) }   // 每一步最多滚动多少点（默认大半屏）
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    let base = outDir + "/" + sanitizeFileName(chatName) + partSuffix(args, now: now)
    let progressStem = base + (updateBase != nil ? "_update" : (continueBase != nil ? "_continue" : ""))
    let progressPath = progressStem + ".progress.jsonl"
    if let attrs = try? FileManager.default.attributesOfItem(atPath: progressPath), ((attrs[.size] as? NSNumber)?.intValue ?? 0) > 0 {
        // 上次的采集没有正常结束（进程被杀或断电）：留下的进度文件改名保留，不覆盖
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = f.string(from: (attrs[.modificationDate] as? Date) ?? now)
        var kept = "\(progressStem).\(stamp).progress.jsonl"
        var k = 2
        while FileManager.default.fileExists(atPath: kept) {
            kept = "\(progressStem).\(stamp)-\(k).progress.jsonl"
            k += 1
        }
        guard (try? FileManager.default.moveItem(atPath: progressPath, toPath: kept)) != nil else {
            print("✗ 上次留下的进度文件 \(progressPath) 无法改名保留，为避免覆盖先停下。请手动把它移走后重试。")
            return 1
        }
        print("提示：发现上次没有正常结束留下的进度文件，已改名保留：\(kept)")
        print("      想把它转成 CSV / JSON，运行：recover \"\(kept)\"")
    }

    print("会话：\(chatName)")
    printUpdateBase(updateBase, chatName: chatName, calendar: cal)
    printContinueBase(continueBase, chatName: chatName, calendar: cal)
    print("数据来源：「聊天记录」窗口的截图 + 系统文字识别（正文可能有个别错字；夹在文字里的表情符号会丢失）")
    let ownNote = ownName != nil && args.opts["me-name"] == nil ? "（沿用上次的导出）" : ""
    print("自己的昵称：\(ownName.map { $0 + ownNote } ?? "未指定（单聊会自动判断；群聊请用 --me-name 指定）")")
    print("3 秒后开始。导出期间请不要动鼠标、键盘和微信窗口；按 Ctrl+C 可提前结束并保存已采集部分。")
    sleep(3)
    signal(SIGINT) { _ in gInterrupted = 1 }

    func moveMouse(_ p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    /// 滚动一下。鼠标悬停在列表上会让那一行多出一个按钮，所以滚完把鼠标移到标题栏再截图。
    func scroll(_ px: Int) {
        moveMouse(inList)
        usleep(50_000)
        postScroll(at: inList, pixels: px)
        usleep(delay)
        moveMouse(outside)
        usleep(110_000)
    }
    var bg = (255, 255, 255)
    var bgKnown = false
    /// 截一张稳定的图：连续两张一样才算稳定；一直在变的像素行（动图）标记出来，比对时跳过。
    var grabTries = 0, grabVolatile = 0      // 最近一次 grab 截了几张、标了多少行「一直在变」（--trace-steps 用）
    func grab() -> (Capture, FrameScan)? {
        var last: (Capture, FrameScan)?
        var diffs: [[Int]] = []
        var tries = 0
        while true {
            guard let cap = captureWindow(win) else { break }
            let top = Int(kOcrListTop * cap.scale)
            if !bgKnown {
                bg = exactBackground(cap.bitmap, top: top)
                bgKnown = true
            }
            let s = scanFrame(cap.bitmap, top: top, x0: Int(kOcrAvatarLeft * cap.scale), x1: cap.bitmap.width - Int(kOcrRightInset * cap.scale),
                              avatarX: Int(kOcrAvatarLeft * cap.scale)..<Int(kOcrAvatarRight * cap.scale), bg: bg)
            tries += 1
            if let l = last, l.1.height == s.height {
                var d: [Int] = []
                for y in 0..<s.height where l.1.sig[y] != s.sig[y] { d.append(y) }
                if d.isEmpty {
                    grabTries = tries
                    grabVolatile = 0
                    return (cap, s)
                }
                diffs.append(d)
            }
            last = (cap, s)
            if !keepWaitingForStableFrame(tries: tries, changed: Set(diffs.suffix(2).joined()).count, height: s.height) { break }
            usleep(110_000)
        }
        guard let l = last else { return nil }
        var s = l.1
        for d in diffs.suffix(2) {
            for y in d {
                for k in max(0, y - 2)...min(s.height - 1, y + 2) { s.volatile[k] = true }
            }
        }
        grabTries = tries
        grabVolatile = s.volatile.filter { $0 }.count
        return (l.0, s)
    }

    moveMouse(outside)
    usleep(300_000)
    guard var (cap, scan) = grab() else {
        print("✗ 截图失败。请确认已给终端 App 打开「屏幕与系统音频录制」权限。")
        return 1
    }
    if cap.scale < 1.5 {
        print("提示：「聊天记录」窗口所在的屏幕不是高分屏，文字识别的准确率会下降。建议把窗口拖到内建显示屏上再导出。")
    }
    let scale = cap.scale
    func expectedShift(_ req: Int) -> Int {
        let pt = req >= 100 ? req + 50 : req * 3 / 2
        return Int(CGFloat(pt) * scale)
    }

    // 判断滚轮方向：先假设负值是往更早的方向
    var olderSign = -1
    var single = false
    scroll(-80)
    if let (c, s) = grab(), let m = registerShift(prev: scan, cur: s, expected: nil), m.shift != 0 {
        olderSign = m.shift > 0 ? -1 : 1
        cap = c
        scan = s
    } else {
        scroll(80)
        if let (c, s) = grab(), let m = registerShift(prev: scan, cur: s, expected: nil), m.shift != 0 {
            olderSign = m.shift > 0 ? 1 : -1
            cap = c
            scan = s
        } else {
            single = true   // 两个方向都滚不动：整个列表只有一屏
        }
    }
    if single, let b = continueBase, b.count > 12 {
        print("✗ 「聊天记录」窗口往两个方向都滚不动（微信可能正忙，或者窗口收不到滚轮事件）。稍等一会儿再运行 --continue。")
        return 3
    }
    // 回到最新一条（列表顶部）
    if !args.flags.contains("from-current") && continueBase == nil && !single {
        let dateLeft = win.rect.width - kOcrDateWidth
        let began = Date()
        var told = false
        let topScreen = ListScreen(scroll: { scroll(olderSign * $0) },
                                   grab: grab,
                                   blocked: { topWindowID(at: inList) != win.id },
                                   pause: { usleep(useconds_t($0 * 1_000_000)) },
                                   interrupted: { gInterrupted != 0 })
        let top = scrollToNewest(
            cap: cap, scan: scan, screen: topScreen,
            fastNewer: {
                moveMouse(inList)
                usleep(40_000)
                for _ in 0..<4 {
                    postScroll(at: inList, pixels: -olderSign * 500)
                    usleep(40_000)
                }
                usleep(delay)
                moveMouse(outside)
                usleep(110_000)
            },
            dateLines: { c, s in
                autoreleasepool {
                    guard let crop = c.image.cropping(to: CGRect(x: 0, y: c.bitmap.height - s.height, width: c.bitmap.width, height: s.height)) else { return [] }
                    return recognizeText(crop, scale: scale).filter { $0.box.minX >= dateLeft }
                }
            },
            note: { _ in
                if !told && Date().timeIntervalSince(began) > 3 {
                    told = true
                    print("正在滚回最新一条（列表顶部）……")
                }
            })
        cap = top.cap
        scan = top.scan
        if top.byDates {
            print("提示：画面里一直有内容在动（动图），是按日期没有再变化判断已经回到最新一条的。")
        }
    }

    if let b = continueBase, !single {
        let dateLeft = win.rect.width - kOcrDateWidth
        var lastNote = Date()
        let seekScreen = ListScreen(scroll: { scroll(olderSign * $0) },
                                    grab: grab,
                                    blocked: { topWindowID(at: inList) != win.id },
                                    pause: { usleep(useconds_t($0 * 1_000_000)) },
                                    interrupted: { gInterrupted != 0 })
        let seek = seekContinueStart(
            anchor: b.anchor, listHeight: Int(listHeight), cap: cap, scan: scan, screen: seekScreen,
            fastOlder: { gentle in
                moveMouse(inList)
                usleep(40_000)
                if gentle {
                    // 上一轮没动（微信在加载更早的一批）：只轻轻滚一下，免得攒下的滚动一起生效、滚过头太多
                    postScroll(at: inList, pixels: olderSign * 60)
                } else {
                    for _ in 0..<4 {
                        postScroll(at: inList, pixels: olderSign * 500)
                        usleep(40_000)
                    }
                }
                usleep(delay)
                moveMouse(outside)
                usleep(110_000)
            },
            dates: { c, s in
                autoreleasepool {
                    guard let crop = c.image.cropping(to: CGRect(x: 0, y: c.bitmap.height - s.height, width: c.bitmap.width, height: s.height)) else { return [] }
                    return recognizeText(crop, scale: scale).filter { $0.box.minX >= dateLeft }
                        .compactMap { parseOcrDate($0.text, calendar: cal) }.sorted()
                }
            },
            note: { d in
                if Date().timeIntervalSince(lastNote) > 3 {
                    lastNote = Date()
                    print("  正在滚到上次停下的位置（不采集），现在到 \(String(isoString(d, cal).prefix(10)))")
                }
            })
        cap = seek.cap
        scan = seek.scan
        let startText = seek.startNewest.map { isoString($0, cal) } ?? "没读出来"
        print("窗口原来的位置上最新的一条消息时间：\(startText)；" + (seek.jumps > 0 ? "已快速往更早滚了 \(seek.jumps) 次，" : "")
              + "再往回滚 \(seek.backed) 次，从和上次导出重叠的地方开始采。")
        if seek.stalled {
            print("⚠ 往上次停下的位置滚的途中滚不动了（微信可能在加载）。从现在的位置开始采：已经导出过的部分会再过一遍（不会重复写进文件），用时较长。")
        }
        if !seek.found {
            print("⚠ 没有找到上次导出过的内容，这次采到的多半接不上，会写成分段文件。")
        }
    }

    let col = OcrCollector(scale: scale, width: win.rect.width)
    col.keepAll = args.flags.contains("verify-stream")
    let dateLeft = win.rect.width - kOcrDateWidth
    guard let writer = JournalWriter(path: progressPath) else {
        print("✗ 无法创建进度文件 \(progressPath)")
        return 1
    }
    let flusher = JournalFlusher(col: col, writer: writer)
    guard flusher.writeHeader(journalHeader(chatName: chatName, ownName: ownName, timeZone: cal.timeZone, started: now, width: win.rect.width,
                                            scale: scale, listHeight: CGFloat(scan.height) / scale, since: sinceDate, maxMessages: maxMessages,
                                            segment: updateBase != nil || continueBase != nil || args.flags.contains("from-current"),
                                            updateOf: updateBase?.fileName, continueOf: continueBase?.fileName)) else {
        print("✗ 进度文件 \(progressPath) 写不进去（磁盘可能满了），没有开始采集。")
        writer.close()
        return 1
    }

    let started = Date()
    var lastReport = Date()
    let screen = ListScreen(scroll: { scroll(olderSign * $0) },
                            grab: grab,
                            blocked: { topWindowID(at: inList) != win.id },
                            pause: { usleep(useconds_t($0 * 1_000_000)) },
                            interrupted: { gInterrupted != 0 },
                            grabInfo: { "截图 \(grabTries) 张，一直在变的行 \(grabVolatile)" })
    let loop = OcrCaptureLoop(col: col, flusher: flusher, screen: screen, scale: scale, bg: bg, cap: cap, scan: scan)
    loop.idleLimit = idleLimit
    loop.stepCap = stepCap
    loop.maxMessages = maxMessages
    loop.sinceDate = sinceDate
    loop.updateStop = updateBase.map { UpdateStop(anchor: $0.anchor) }
    loop.single = single
    loop.trace = args.flags.contains("trace-steps")
    col.onNewLine = { [unowned loop] l in
        guard l.x0 >= dateLeft, let d = parseOcrDate(l.text, calendar: cal) else { return }
        if loop.oldest == nil || d < loop.oldest! { loop.oldest = d }
        loop.updateStop?.see(d)
    }
    loop.onProgress = { l in
        guard Date().timeIntervalSince(lastReport) > 3 else { return }
        lastReport = Date()
        let oldestText = l.oldest.map { String(isoString($0, cal).prefix(10)) } ?? "?"
        print("  已采集约 \(col.avatarTotal) 条，最早到 \(oldestText)，用时 \(Int(Date().timeIntervalSince(started))) 秒")
    }
    loop.run()
    let complete = loop.complete
    let steps = loop.steps
    let lowMatches = loop.lowMatches
    let stopReason = loop.stopReason
    let limitReached = loop.limitReached
    let oldest = loop.oldest
    moveMouse(outside)
    _ = flusher.flush(all: true, dropLast: !complete, steps: steps, oldest: oldest, lowMatches: lowMatches)
    flusher.writeEnd(complete: complete, limit: limitReached, stopReason: stopReason, steps: steps, lowMatches: lowMatches)
    writer.close()
    // 采集已经结束，内容都在进度文件里了：收尾期间再按 Ctrl+C 就直接退出，之后可以用 recover 重新生成
    signal(SIGINT, SIG_DFL)

    guard let journal = JournalFile(path: progressPath) else {
        print("✗ 读不到进度文件 \(progressPath)")
        return 1
    }
    var extra: [String] = []
    if col.rescued > 0 { extra.append("有 \(col.rescued) 处很短的文字在整幅识别时被漏掉，已放大后补识别") }
    if lowMatches > 0 { extra.append("有 \(lowMatches) 步相邻两张截图的吻合度偏低（画面里有动图或正在加载的图片），已按位置接上") }
    if loop.textJoins > 0 {
        extra.append("有 \(loop.textJoins) 处相邻两张截图接不上（多半是图片加载完把版面撑高了），已按文字内容对位接上"
                     + (loop.backSearches > 0 ? "，其中 \(loop.backSearches) 处往回滚了才找到接点" : ""))
    }
    if loop.resumed > 0 {
        extra.append("途中有 \(loop.resumed) 次连着几步滚不动，来回滚动确认后发现后面还有内容（微信当时在加载），已接着采")
    }
    var stats = ExportStats(complete: complete, gaps: col.gapTotal, steps: steps, started: started, stopReason: stopReason,
                            sourceLabel: kOcrSourceLabel, showSenders: true, extra: extra)
    stats.limitReached = limitReached
    let paths = exportPaths(base: base, date: now)
    var config = JournalExportConfig(chatName: chatName, ownName: ownName, since: sinceDate, maxMessages: maxMessages, calendar: cal, now: now,
                                     csvPath: paths.csv, jsonPath: paths.json, width: win.rect.width,
                                     debugLayout: args.flags.contains("debug-layout"))
    let keep = args.flags.contains("keep-progress")
    if let b = updateBase {
        // 增量：和上次备份的末尾对齐，只输出它之后的消息
        let reached = complete || (loop.updateStop?.reached ?? false)
        if applyUpdate(base: b, journal: journal, reachedBase: reached, outBase: base, config: &config, stats: &stats) {
            if !keep { try? FileManager.default.removeItem(atPath: progressPath) }
            print("\n结束：\(stopReason)（滚动 \(steps) 次，用时 \(Int(Date().timeIntervalSince(started))) 秒）")
            for line in stats.extra { print("  " + line) }
            print("  上次备份之后没有新消息，没有写出文件。")
            return 0
        }
    }
    if let b = continueBase {
        // 接着上次的导出：和它最早的一段对齐，把更早的消息并进同一个文件
        let outcome = applyContinue(base: b, journal: journal, complete: complete, outBase: base, config: &config, stats: &stats)
        if outcome == .nothingNew || outcome == .notReached {
            if !keep { try? FileManager.default.removeItem(atPath: progressPath) }
            print("\n结束：\(stopReason)（滚动 \(steps) 次，用时 \(Int(Date().timeIntervalSince(started))) 秒）")
            for line in stats.extra { print("  " + line) }
            if outcome == .nothingNew { print("  没有采到比上次导出更早的消息，\(b.fileName) 没有改动。") }
            return complete && outcome == .nothingNew ? 0 : 3
        }
    }
    let code = exportFromJournal(journal, stats: stats, config: config,
                                 onSuccess: { if !keep { try? FileManager.default.removeItem(atPath: progressPath) } },
                                 onFailure: { "已采集的内容还在 \(progressPath)，可以用 recover 重新生成" })
    if code == 1 { return code }
    if keep { print("  进度文件已保留：\(progressPath)") }
    if col.keepAll {
        let cmp = compareStreamWithLegacy(col: col, complete: complete, stats: stats, config: config)
        for line in cmp.report { print("  " + line) }
        if !cmp.same { return 5 }
    }
    return code
}

/// 用一次性处理的做法把同一批数据再算一遍，和边采边写写出的两个文件逐字节比较。
func compareStreamWithLegacy(col: OcrCollector, complete: Bool, stats: ExportStats, config c: JournalExportConfig)
    -> (same: Bool, messages: [Message], report: [String]) {
    let msgs = legacyOcrMessages(lines: col.allLines, avatars: col.allAvatars, blobs: col.allBlobs, gapsAt: col.allGaps, width: col.width,
                                 docEnd: CGFloat(col.committedPx) / col.scale, dropLast: !complete, calendar: c.calendar,
                                 chatName: c.chatName, ownName: c.ownName, since: c.since, maxMessages: c.maxMessages)
    var plain = stats
    plain.extra = []
    let meta = exportMeta(chatName: c.chatName, now: c.now, calendar: c.calendar, stats: plain, count: msgs.count)
    let want = [Data(renderCSV(msgs).utf8), Data(renderJSON(msgs, meta: meta).utf8)]
    let got = [c.csvPath, c.jsonPath].map { (try? Data(contentsOf: URL(fileURLWithPath: $0))) ?? Data() }
    if got == want {
        return (true, msgs, ["✓ --verify-stream：边采边写的结果和一次性处理的结果逐字节一致（\(msgs.count) 条，CSV \(want[0].count) 字节，JSON \(want[1].count) 字节）"])
    }
    var report: [String] = []
    for (k, name) in ["CSV", "JSON"].enumerated() where got[k] != want[k] {
        var i = 0
        let n = min(got[k].count, want[k].count)
        while i < n && got[k][i] == want[k][i] { i += 1 }
        report.append("✗ --verify-stream：\(name) 不一致：边采边写 \(got[k].count) 字节，一次性处理 \(want[k].count) 字节，第一处不同在第 \(i) 字节")
    }
    return (false, msgs, report)
}

/// recover：把进度文件转成 CSV / JSON。用于采集进程被强杀、断电之后，或者想用新的规则、新的 --me-name 重新生成。
func runRecover(_ args: Args) -> Int32 {
    guard let path = args.positional.first else {
        print("用法：recover <进度文件路径> [--out 目录] [--name 名称] [--me-name 昵称] [--since yyyy-MM-dd] [--max-messages N]")
        return 1
    }
    guard FileManager.default.fileExists(atPath: path), let journal = JournalFile(path: path) else {
        print("✗ 读不到进度文件 \(path)")
        return 1
    }
    guard (journal.header["format"] as? String) == kJournalFormat else {
        print("✗ 这不是截图识别模式的进度文件（没有找到文件头）。")
        return 1
    }
    if let v = journal.header["v"] as? Int, v > kJournalVersion {
        print("✗ 这个进度文件的格式版本（\(v)）比本脚本支持的（\(kJournalVersion)）新，请用新版脚本恢复。")
        return 1
    }
    var cal = Calendar.current
    if let tz = (journal.header["tz"] as? String).flatMap({ TimeZone(identifier: $0) }) { cal.timeZone = tz }
    let now = Date()
    let chatName = args.opts["name"] ?? (journal.header["chat"] as? String) ?? "chat"
    let ownName = args.opts["me-name"] ?? (journal.header["me_name"] as? String)
    var since = parseJournalNum(journal.header["since"]).map { Date(timeIntervalSince1970: $0) }
    if let s = args.opts["since"] {
        guard let p = parseTimeLabel(s, now: now, calendar: cal) else {
            print("✗ --since 的日期格式应为 yyyy-MM-dd")
            return 1
        }
        since = p.date
    }
    var maxMessages = journal.header["max_messages"] as? Int
    if args.opts["max-messages"] != nil {
        guard let m = args.int("max-messages"), m > 0 else {
            print("✗ --max-messages 应为正整数")
            return 1
        }
        maxMessages = m
    }
    let width = CGFloat(parseJournalNum(journal.header["width"]) ?? 560)
    let started = parseJournalNum(journal.header["started"]).map { Date(timeIntervalSince1970: $0) } ?? now
    var outDir = args.opts["out"] ?? (path as NSString).deletingLastPathComponent
    if outDir.isEmpty { outDir = "." }
    try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
    // 分段采集（--from-current）或没跑完的增量（--update）留下的进度文件：恢复出来的也是分段文件，
    // 文件名带 _part-，不会被 --update 当成完整的备份接在后面
    let updateOf = journal.header["update_of"] as? String
    let continueOf = journal.header["continue_of"] as? String
    let segment = (journal.header["segment"] as? Bool) ?? ((path as NSString).lastPathComponent.contains("_part-"))
    // 不覆盖已有的导出文件
    let base = outDir + "/" + sanitizeFileName(chatName) + (segment ? partStamp(started) : "")
    var paths = exportPaths(base: base, date: started)
    var k = 1
    while FileManager.default.fileExists(atPath: paths.csv) || FileManager.default.fileExists(atPath: paths.json) {
        paths = exportPaths(base: base + (k == 1 ? "_recovered" : "_recovered\(k)"), date: started)
        k += 1
    }

    let tail = journal.end ?? journal.lastCkpt ?? [:]
    var extra: [String] = []
    if let r = tail["rescued"] as? Int, r > 0 { extra.append("有 \(r) 处很短的文字在整幅识别时被漏掉，已放大后补识别") }
    if let l = tail["low_matches"] as? Int, l > 0 { extra.append("有 \(l) 步相邻两张截图的吻合度偏低（画面里有动图或正在加载的图片），已按位置接上") }
    var stats = ExportStats(complete: (journal.end?["complete"] as? Bool) ?? false, gaps: (tail["gaps"] as? Int) ?? 0,
                            steps: (tail["steps"] as? Int) ?? 0, started: now,
                            stopReason: (journal.end?["stop_reason"] as? String) ?? "采集进程中途退出，没有正常结束",
                            sourceLabel: (journal.header["source"] as? String) ?? kOcrSourceLabel, showSenders: true, extra: extra)
    stats.quiet = args.flags.contains("quiet")
    stats.limitReached = (journal.end?["limit"] as? Bool) ?? false
    if !stats.quiet {
        print("从进度文件恢复：\(journal.rowCount) 条消息" + (journal.end == nil ? "（采集进程没有正常结束）" : ""))
        if let u = updateOf {
            print("提示：这份进度文件来自一次没跑完的增量备份（接在 \(u) 之后）。恢复出来的是分段文件，里面可能有和上次备份重复的消息，")
            print("      也不会被 --update 当成基准。要完成增量，直接重新运行 export --update 即可。")
        } else if segment && continueOf == nil {
            print("提示：这份进度文件来自 --from-current 的分段采集，恢复出来的也是分段文件。")
        }
    }
    var config = JournalExportConfig(chatName: chatName, ownName: ownName, since: since, maxMessages: maxMessages, calendar: cal, now: now,
                                     csvPath: paths.csv, jsonPath: paths.json, width: width, debugLayout: args.flags.contains("debug-layout"))
    if let c = continueOf {
        // 没跑完的 --continue：和它接着的那份导出对齐，接得上就并进去（和正常结束时一样），接不上才写成分段文件
        let basePath = (outDir as NSString).appendingPathComponent((c as NSString).lastPathComponent)
        if since != nil || maxMessages != nil {
            if !stats.quiet { print("提示：这份进度文件来自 --continue。加了 --since / --max-messages 时不并进上次的导出，只恢复成分段文件。") }
        } else if let b = loadContinueBase(path: basePath), continueBaseProblem(b) == nil {
            if !stats.quiet { print("这份进度文件来自 --continue（接着 \(c) 往更早采）：恢复出来的消息会并进那份导出。") }
            let outcome = applyContinue(base: b, journal: journal, complete: stats.complete, outBase: outDir + "/" + sanitizeFileName(chatName),
                                        config: &config, stats: &stats)
            if outcome == .nothingNew || outcome == .notReached {
                if !stats.quiet { print("  进度文件里没有比 \(c) 更早的消息（都是它已经有的），没有写出文件。") }
                return 0
            }
        } else if !stats.quiet {
            print("提示：这份进度文件来自 --continue，但在 \(outDir) 里找不到它接着的那份导出（\(c)），只恢复成分段文件。")
        }
    }
    return exportFromJournal(journal, stats: stats, config: config, onSuccess: {}, onFailure: { "进度文件没有被改动" })
}

// MARK: - selftest：不依赖微信的逻辑自测

func runSelftest() -> Int32 {
    var checks = 0
    var failures = 0
    func check(_ cond: Bool, _ name: String) {
        checks += 1
        if !cond {
            failures += 1
            print("  ✗ " + name)
        }
    }

    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    var nc = DateComponents()
    nc.year = 2026
    nc.month = 12
    nc.day = 9
    nc.hour = 15
    let now = cal.date(from: nc)!   // 2026-12-09 星期三 15:00
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = cal.timeZone
    fmt.dateFormat = "yyyy-MM-dd HH:mm"
    func t(_ label: String) -> String {
        guard let p = parseTimeLabel(label, now: now, calendar: cal) else { return "nil" }
        return fmt.string(from: p.date) + (p.hasTime ? "" : " (仅日期)")
    }

    // 时间标签
    let timeCases: [(String, String)] = [
        ("14:20", "2026-12-09 14:20"),
        ("昨天 09:05", "2026-12-08 09:05"),
        ("前天 23:59", "2026-12-07 23:59"),
        ("星期一 18:30", "2026-12-07 18:30"),
        ("星期三 08:00", "2026-12-02 08:00"),
        ("周日 10:00", "2026-12-06 10:00"),
        ("2025年3月2日 18:05", "2025-03-02 18:05"),
        ("2026年12月9日 9:07", "2026-12-09 09:07"),
        ("3月2日 下午6:05", "2026-03-02 18:05"),
        ("12月25日 10:00", "2025-12-25 10:00"),
        ("下午2:20", "2026-12-09 14:20"),
        ("凌晨12:30", "2026-12-09 00:30"),
        ("中午12:10", "2026-12-09 12:10"),
        ("晚上11:45", "2026-12-09 23:45"),
        ("2024/11/5 9:07", "2024-11-05 09:07"),
        ("Yesterday 21:40", "2026-12-08 21:40"),
        ("Monday 7:15 PM", "2026-12-07 19:15"),
        ("2025年3月2日 星期日 18:05", "2025-03-02 18:05"),
        ("2025-03-02", "2025-03-02 00:00 (仅日期)"),
        ("明天 14:20 开会", "nil"),
        ("好的", "nil"),
        ("2月30日 10:00", "nil"),
        ("25:00", "nil"),
        ("14:20 见", "nil"),
        ("", "nil"),
    ]
    for (label, want) in timeCases {
        let got = t(label)
        check(got == want, "时间标签「\(label)」应为 \(want)，实际 \(got)")
    }

    // 「内容 + 日期时间」拆分
    func sp(_ title: String) -> String {
        let r = splitInlineTime(title, now: now, calendar: cal)
        return "[" + r.content + "] " + (r.time.map { fmt.string(from: $0.date) } ?? "nil")
    }
    let splitCases: [(String, String)] = [
        ("好的 2026年12月9日 18:05", "[好的] 2026-12-09 18:05"),
        ("第一行\n第二行 2025年3月2日 9:07", "[第一行\n第二行] 2025-03-02 09:07"),
        ("2026年12月9日 18:05", "[] 2026-12-09 18:05"),
        ("明天 14:20 开会 2026年12月9日 18:05", "[明天 14:20 开会] 2026-12-09 18:05"),
        ("看 2025年1月1日 10:00 2026年12月9日 18:05", "[看 2025年1月1日 10:00] 2026-12-09 18:05"),
        ("带空格 的 内容  2026年1月5日 08:00", "[带空格 的 内容] 2026-01-05 08:00"),
        ("昨天聊过 昨天 18:05", "[昨天聊过] 2026-12-08 18:05"),
        ("没有时间的行", "[没有时间的行] nil"),
        ("我 18:05 到", "[我 18:05 到] nil"),
        ("日期不合法 2026年13月40日 18:05", "[日期不合法 2026年13月40日 18:05] nil"),
    ]
    for (title, want) in splitCases {
        let got = sp(title)
        check(got == want, "拆分「\(title)」应为 \(want)，实际 \(got)")
    }

    // 拼接去重
    var acc = ["d", "e", "f"]
    check(mergeOlder(&acc, ["b", "c", "d", "e"]) == MergeOutcome(added: 2, overlap: 2, gap: false, jumped: false)
          && acc == ["b", "c", "d", "e", "f"], "普通重叠")
    check(mergeOlder(&acc, ["b", "c", "d"]) == MergeOutcome(added: 0, overlap: 3, gap: false, jumped: false)
          && acc.count == 5, "整屏重叠不新增")
    check(mergeOlder(&acc, ["x", "y"]) == MergeOutcome(added: 0, overlap: 0, gap: true, jumped: false)
          && acc.count == 5, "零重叠报告缺口且不修改")
    check(mergeOlder(&acc, ["d", "e"]) == MergeOutcome(added: 0, overlap: 2, gap: false, jumped: true, offset: 2)
          && acc.count == 5, "视图跳到已采集范围内部")
    check(mergeOlder(&acc, ["e", "f"]).jumped && acc.count == 5, "视图跳到已采集范围尾部")

    var rep = ["好的", "好的", "在吗"]
    check(mergeOlder(&rep, ["好的", "好的", "好的"]).added == 1 && rep == ["好的", "好的", "好的", "在吗"], "重复文本取最长重叠")
    var rep2 = ["嗯", "a", "嗯", "b"]
    check(mergeOlder(&rep2, ["z", "嗯", "a"]).added == 1 && rep2 == ["z", "嗯", "a", "嗯", "b"], "重复文本不错位")

    var empty: [String] = []
    check(mergeOlder(&empty, ["a", "b"]).added == 2 && empty == ["a", "b"], "首屏直接采纳")
    check(mergeOlder(&empty, []) == MergeOutcome(added: 0, overlap: 0, gap: false, jumped: false), "空屏")
    var short = ["c"]
    check(mergeOlder(&short, ["a", "b", "c"]).added == 2 && short == ["a", "b", "c"], "新一屏比已采集内容长")

    // 多屏模拟：一段含大量重复内容的「聊天」，按不同窗口大小和步长滚动后应完整还原。
    // newestFirst 模拟「聊天记录」窗口：屏幕上是新→旧，读出来先反转再拼接。
    let chat = (0..<400).map { i in i % 7 == 0 ? "好的" : (i % 11 == 0 ? "嗯" : "消息\(i)") }
    for newestFirst in [false, true] {
        let src = newestFirst ? kHistorySource : kMainSource
        for (win, stride) in [(12, 5), (9, 8), (20, 1), (7, 3)] {
            func screen(_ top: Int) -> [Row] {
                let rows = chat[top..<(top + win)].map { Row(text: $0) }
                return chronological(newestFirst ? Array(rows.reversed()) : rows, src)
            }
            var got: [Row] = []
            var top = chat.count - win
            _ = mergeOlder(&got, screen(top))
            var ok = true
            while top > 0 {
                top = max(0, top - stride)
                if mergeOlder(&got, screen(top)).gap { ok = false }
            }
            check(ok && got.map { $0.text } == chat, "多屏还原 \(src.name) 窗口\(win) 步长\(stride)")
        }
    }

    // 昵称匹配与发送人映射
    check(editDistance("kitten", "sitting") == 3 && editDistance("", "abc") == 3 && editDistance("同", "同") == 0, "编辑距离")
    check(namesMatch("AliceZhao", "Alice Zhao") && namesMatch("🌸小花🌸", "小花") && namesMatch("AliceZha0", "AliceZhao")
          && namesMatch("verylongna", "VeryLongNameOfGroup"), "昵称匹配：空格、表情、个别错字、截断")
    check(!namesMatch("小明", "小红") && !namesMatch("abc", "abcd") && !namesMatch("", "x") && !namesMatch("🌸", "🌸"), "昵称匹配：短名字必须完全相等")
    func cls(_ names: [String], _ chat: String, _ own: String?) -> String {
        return classifySenders(names, chatName: chat, ownName: own).sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.sender):\($0.value.name)" }.joined(separator: " ")
    }
    check(cls(["walker", "AliceZhao", "walker", ""], "AliceZhao", "walker") == "AliceZhao=other:AliceZhao walker=me:walker", "单聊：自己和对方")
    check(cls(["Alice Zhao", "未识别昵称1"], "AliceZhao", nil) == "Alice Zhao=other:AliceZhao 未识别昵称1=me:未识别昵称1", "单聊：不知道自己的昵称，按排除法")
    check(cls(["X", "张三"], "张三", "阿青") == "X=me:阿青 张三=other:张三", "单聊：自己的昵称没对上，按排除法")
    check(cls(["甲", "乙", "阿青"], "家庭群", "阿青") == "乙=other:乙 甲=other:甲 阿青=me:阿青", "群聊：认出自己")
    check(cls(["甲", "乙", "丙"], "家庭群", "阿青") == "丙=other:丙 乙=other:乙 甲=other:甲", "群聊：自己没发言或昵称对不上")
    check(cls(["", ""], "张三", "阿青").isEmpty, "没有昵称")

    // 行 → 消息：「聊天记录」窗口
    let hrows = [
        Row(text: "早 2026年12月8日 09:05", senderName: "张 三", senderSeen: true),
        Row(text: "早啊, \"你\"好\n第二行 2026年12月8日 09:06", senderName: "阿青", senderSeen: true),
        Row(text: "[图片] 2026年12月8日 09:07"),
        Row(text: "2026年12月8日 09:08"),
        Row(text: "", isGap: true),
        Row(text: "你撤回了一条消息 2026年12月9日 10:00"),
        Row(text: "没有时间的行"),
        Row(text: "他撤回了一条消息 2026年12月9日 10:01", senderName: "阿青", senderSeen: true),
    ]
    let hm = buildMessages(rows: hrows, source: kHistorySource, now: now, calendar: cal, chatName: "张三", ownName: "阿青")
    check(hm.count == 8 && hm.map { $0.index } == [1, 2, 3, 4, 5, 6, 7, 8], "history：每行一条消息，序号连续")
    check(hm[0].content == "早" && hm[0].time == "2026-12-08T09:05:00+08:00" && hm[0].timeSource == "exact"
          && hm[0].sender == "other" && hm[0].senderName == "张三" && hm[0].type == "text", "history：对方消息，昵称用会话名的准确写法")
    check(hm[1].content == "早啊, \"你\"好\n第二行" && hm[1].sender == "me" && hm[1].senderName == "阿青", "history：自己消息，多行内容")
    check(hm[2].type == "image" && hm[2].sender == "unknown" && hm[2].senderName.isEmpty, "history：图片占位与未知发送人")
    check(hm[3].content == kNonTextPlaceholder && hm[3].type == "non_text" && hm[3].timeSource == "exact", "history：只有时间的行")
    check(hm[4].type == "gap" && hm[4].time.isEmpty, "history：缺口标记")
    check(hm[5].type == "system" && hm[5].sender == "system", "history：没有发送人的撤回提示算系统消息")
    check(hm[6].content == "没有时间的行" && hm[6].time.isEmpty && hm[6].timeSource.isEmpty, "history：没有时间的行原样保留")
    check(hm[7].type == "text" && hm[7].sender == "me", "history：有发送人的行不算系统消息")

    // 行 → 消息：主聊天窗口
    let mrows = [
        Row(text: "昨天 09:05"),
        Row(text: "早"),
        Row(text: "", isGap: true),
        Row(text: "之后"),
    ]
    let mm = buildMessages(rows: mrows, source: kMainSource, now: now, calendar: cal, chatName: "张三", ownName: "阿青")
    check(mm.count == 3, "main：时间分隔条不算消息")
    check(mm[0].content == "早" && mm[0].time == "2026-12-08T09:05:00+08:00" && mm[0].timeSource == "separator"
          && mm[0].sender == "unknown", "main：近似时间，发送人未知")
    check(mm[1].type == "gap" && mm[2].time.isEmpty, "main：缺口后时间清空")

    check(guessType("[视频]") == "video" && guessType("[Photo]") == "image" && guessType("[随便写的]") == "text"
          && guessType("他撤回了一条消息") == "system" && guessType("我说他撤回了一条消息，然后呢") == "text", "类型判断")

    // 序列化
    check(csvField("a,b") == "\"a,b\"" && csvField("他说\"好\"") == "\"他说\"\"好\"\"\"" && csvField("一\n二") == "\"一\n二\""
          && csvField("一\r\n二") == "\"一\r\n二\"" && csvField("普通") == "普通", "CSV 转义")
    check(jsonString("a\"b\\c\n\t\u{01}") == "\"a\\\"b\\\\c\\n\\t\\u0001\"", "JSON 转义")
    let json = renderJSON(hm, meta: [("chat", jsonString("张三")), ("message_count", "8")])
    if let obj = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
       let arr = obj["messages"] as? [[String: Any]] {
        check(arr.count == 8 && (arr[1]["content"] as? String) == "早啊, \"你\"好\n第二行"
              && (arr[0]["time"] as? String) == "2026-12-08T09:05:00+08:00" && (obj["chat"] as? String) == "张三", "JSON 可解析且内容一致")
    } else {
        check(false, "JSON 可解析")
    }
    let csv = renderCSV(hm)
    check(csv.hasPrefix("\u{FEFF}index,time,time_source,sender,sender_name,type,content\r\n")
          && csv.contains("2,2026-12-08T09:06:00+08:00,exact,me,阿青,text,\"早啊, \"\"你\"\"好\n第二行\"\r\n"), "CSV 表头与转义后的行")

    check(maskText("昨天 09:05") == "汉汉 99:99(8字)" && maskText("Hi 你好!") == "aa 汉汉!(6字)", "脱敏")
    check(sampleIndexes(10, head: 2, tail: 3) == [0, 1, 7, 8, 9] && sampleIndexes(3, head: 2, tail: 3) == [0, 1, 2]
          && sampleIndexes(0, head: 2, tail: 2).isEmpty, "抽样下标")
    check(sanitizeFileName("a/b:c\n") == "a_b_c_" && sanitizeFileName("  ") == "chat", "文件名清理")

    check(looksHidden(nodesPerWindow: [3, 6, 6, 6]) && looksHidden(nodesPerWindow: []) && looksHidden(nodesPerWindow: [14])
          && !looksHidden(nodesPerWindow: [3, 68]) && !looksHidden(nodesPerWindow: [15]), "界面读不到的判断：按窗口分别看，不看合计")

    // ── 截图识别模式 ──
    func lcg(_ seed: inout UInt64) -> UInt64 {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return seed >> 17
    }
    func frameOf(_ sigs: [UInt64], _ blanks: [Bool], _ off: Int, _ h: Int = 600) -> FrameScan {
        return FrameScan(height: h, sig: Array(sigs[off..<(off + h)]), blank: Array(blanks[off..<(off + h)]),
                         avatar: [Bool](repeating: false, count: h), volatile: [Bool](repeating: false, count: h))
    }
    var seed: UInt64 = 42
    var docSig: [UInt64] = []
    var docBlank: [Bool] = []
    for i in 0..<5000 {
        let blank = (i / 13) % 3 == 0
        docBlank.append(blank)
        docSig.append(blank ? 7 : lcg(&seed))
    }
    let fa = frameOf(docSig, docBlank, 1000)
    check(registerShift(prev: fa, cur: frameOf(docSig, docBlank, 1410), expected: 400)?.shift == 410, "配准：往更早的方向滚了 410 行")
    check(registerShift(prev: fa, cur: frameOf(docSig, docBlank, 1410), expected: nil)?.shift == 410, "配准：没有预期值也能对上")
    check(registerShift(prev: fa, cur: frameOf(docSig, docBlank, 870), expected: 0)?.shift == -130, "配准：往回滚")
    check(registerShift(prev: fa, cur: fa, expected: 400)?.shift == 0, "配准：没有移动")
    check(registerShift(prev: fa, cur: frameOf(docSig, docBlank, 3000), expected: 400) == nil, "配准：不相干的两帧对不上")
    var perSig: [UInt64] = []
    var perBlank: [Bool] = []
    for i in 0..<5000 {
        let k = i % 130
        perBlank.append(k >= 100)
        perSig.append(k >= 100 ? 7 : UInt64(k + 1) &* 2654435761)
    }
    let pa = frameOf(perSig, perBlank, 1000)
    check(registerShift(prev: pa, cur: frameOf(perSig, perBlank, 1410), expected: 400)?.shift == 410, "配准：内容周期重复时取离预期最近的位移")
    check(registerShift(prev: pa, cur: frameOf(perSig, perBlank, 1410), expected: 285)?.shift == 280, "配准：周期重复时预期值决定取哪一个")
    // 重叠区域里有一大块每次截图都不一样的内容（动图）：标记出来之后照样能对上
    let vbBase = frameOf(docSig, docBlank, 1410)
    var vSig = vbBase.sig
    var vBlank = vbBase.blank
    var vVol = [Bool](repeating: false, count: 600)
    for y in 0..<150 {
        vSig[y] = UInt64(y) &+ 987654321
        vBlank[y] = false
        vVol[y] = true
    }
    let vb = FrameScan(height: 600, sig: vSig, blank: vBlank, avatar: vbBase.avatar, volatile: vVol)
    let vbUnmarked = FrameScan(height: 600, sig: vSig, blank: vBlank, avatar: vbBase.avatar, volatile: [Bool](repeating: false, count: 600))
    check(registerShift(prev: fa, cur: vb, expected: 400)?.shift == 410, "配准：跳过一直在变的像素行")
    check(registerShift(prev: fa, cur: vbUnmarked, expected: 400) == nil, "配准：动图占了大半个重叠区又没标出来时，宁可报对不上")
    // 整幅画面都在变（每一行都标成了「一直在变」）：一行都没比过，不能当成「没有滚动」
    let moved = frameOf(docSig, docBlank, 1410)
    let allVol = FrameScan(height: 600, sig: moved.sig, blank: moved.blank, avatar: moved.avatar, volatile: [Bool](repeating: true, count: 600))
    var mostVol = [Bool](repeating: true, count: 600)
    for y in 0..<100 { mostVol[y] = false }
    let fewLeft = FrameScan(height: 600, sig: fa.sig, blank: fa.blank, avatar: fa.avatar, volatile: mostVol)
    var someVol = [Bool](repeating: false, count: 600)
    for y in 200..<420 { someVol[y] = true }
    let stillSame = FrameScan(height: 600, sig: fa.sig, blank: fa.blank, avatar: fa.avatar, volatile: someVol)
    check(registerShift(prev: fa, cur: allVol, expected: 400)?.shift != 0 && registerShift(prev: allVol, cur: fa, expected: 400)?.shift != 0
          && registerShift(prev: fa, cur: fewLeft, expected: 400)?.shift == 0 && (registerShift(prev: fa, cur: fewLeft, expected: 400)?.informative ?? 0) >= 24
          && registerShift(prev: fa, cur: stillSame, expected: 400)?.shift == 0,
          "配准：整幅画面都在变时不当成「没有滚动」；只有一部分在变、其余完全相同时仍然算没有滚动")
    check(keepWaitingForStableFrame(tries: 3, changed: 0, height: 1166) && !keepWaitingForStableFrame(tries: 6, changed: 240, height: 1166)
          && keepWaitingForStableFrame(tries: 6, changed: 600, height: 1166) && keepWaitingForStableFrame(tries: 39, changed: 1166, height: 1166)
          && !keepWaitingForStableFrame(tries: 40, changed: 1166, height: 1166),
          "截图：只是局部在变（动图）不多等，大半个画面都在变时接着等，但有上限")
    check(runs([false, true, true, false, false, true, false, true], from: 0, to: 8, maxGap: 1) == [1..<3, 5..<8], "连续区段（允许小空隙）")

    func od(_ s: String) -> String { return parseOcrDate(s, calendar: cal).map { fmt.string(from: $0) } ?? "nil" }
    check(od("2026年12月9日 20:56") == "2026-12-09 20:56" && od("2026年12月9日20:54") == "2026-12-09 20:54"
          && od("2026 年1月5日 9：07") == "2026-01-05 09:07" && od("2026年13月9日 20:56") == "nil" && od("昨天 20:56") == "nil",
          "截图识别：行首日期解析")

    func dl(_ t: String, _ x0: CGFloat, _ x1: CGFloat, _ y: CGFloat, conf: Float = 1, h: CGFloat = 15) -> DocLine {
        return DocLine(text: t, x0: x0, x1: x1, y0: y, y1: y + h, conf: conf)
    }
    check(joinWrappedLines([dl("第一行写满了", 68, 440, 100), dl("接着写", 68, 120, 120), dl("新的一段", 68, 130, 140)], wrapEdge: 443)
          == "第一行写满了接着写\n新的一段", "截图识别：自动折行的行接起来，真正的换行保留")
    check(joinWrappedLines([dl("hello world this is", 68, 430, 100), dl("a test", 68, 110, 120)], wrapEdge: 443)
          == "hello world this is a test", "截图识别：英文折行处补空格")
    check(joinWrappedLines([dl("左半", 68, 100, 100), dl("右半", 150, 180, 101)], wrapEdge: 443) == "左半 右半", "截图识别：同一行被拆开的片段合并")

    // 切分与整理：合成一段长图坐标下的内容
    var sLines: [DocLine] = []
    var sAvatars: [DocAvatar] = []
    var sBlobs: [InkBlob] = []
    let sigA = [Int](repeating: 200, count: 108), sigB = [Int](repeating: 40, count: 108)
    func head(_ top: CGFloat, _ name: String, _ date: String, sig: [Int]?) {
        if let s = sig { sAvatars.append(DocAvatar(y0: top, y1: top + 34, sig: s)) }
        if !name.isEmpty { sLines.append(dl(name, 68, 68 + CGFloat(name.count) * 12, top + 3, h: 13)) }
        if !date.isEmpty { sLines.append(dl(date, 411, 532, top + 4, conf: 0.5, h: 12)) }
    }
    head(10, "阿青", "2026年12月9日 20:56", sig: sigA)
    sLines.append(dl("你好呀", 68, 110, 33))
    head(75, "小张", "2026年12月9日20:55", sig: sigB)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 100, width: 140, height: 248), fill: 1, colorful: 0.4))
    sLines.append(dl("图里的字", 80, 150, 200, h: 7))
    head(371, "小张", "2026年12月9日 20:50", sig: sigB)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 392, width: 248, height: 114), fill: 1, colorful: 0.05))
    sLines += [dl("标题文字", 78, 200, 405, h: 14), dl("描述", 78, 110, 428, h: 12), dl("缩略图里的字", 262, 300, 440, h: 7),
               dl("某某应用", 96, 150, 484, h: 12)]
    head(530, "阿青", "2026年12月9日 20:40", sig: sigA)
    var moving = InkBlob(rect: CGRect(x: 68, y: 552, width: 100, height: 80), fill: 0.9, colorful: 0.6)
    moving.animated = true
    sBlobs.append(moving)
    head(640, "阿育", "2026年12月9日 20:39", sig: sigA)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 663, width: 18, height: 18), fill: 1, colorful: 0.9))
    head(705, "", "2026年12月9日 20:38", sig: sigA)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 730, width: 6, height: 12), fill: 1, colorful: 0))
    head(770, "小张", "2026年12月9日 20:30", sig: sigB)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 795, width: 160, height: 90), fill: 1, colorful: 0.5))
    sLines.append(dl("0:15", 200, 222, 868, h: 10))
    head(910, "小张", "2026年12月9日 20:20", sig: sigB)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 932, width: 248, height: 114), fill: 1, colorful: 0.1))
    sLines += [dl("报告.pdf", 78, 140, 945, h: 14), dl("1.2 MB", 78, 120, 968, h: 12), dl("微信电脑版", 78, 140, 1024, h: 12)]
    head(1060, "小张", "2026年12月9日 20:10", sig: sigB)
    sBlobs.append(InkBlob(rect: CGRect(x: 68, y: 1082, width: 248, height: 114), fill: 1, colorful: 0.02))
    sLines += [dl("阿青和小张的聊天记录", 78, 220, 1095, h: 14), dl("阿青：你好", 78, 150, 1118, h: 12), dl("聊天记录", 78, 130, 1174, h: 12)]
    sAvatars.append(DocAvatar(y0: 1210, y1: 1244, sig: sigA))
    sLines.append(dl("很长很长的昵称 2026年12月8日 08:05", 68, 420, 1213, h: 13))
    sLines += [dl("这一行一直写到了折行的地方", 68, 441, 1233), dl("然后接着写完。", 68, 170, 1253)]
    head(1290, "小张", "2026年12月8日 08:00", sig: nil)        // 头像没检测到，只有日期
    sLines.append(dl("最早的一条", 68, 140, 1313, conf: 0.3))
    let sRows = splitRows(lines: sLines, avatars: sAvatars, blobs: sBlobs, gapsAt: [705], width: 560, docEnd: 1360)
    let sDone = sRows.map { composeOcrRow($0, wrapEdge: 443, calendar: cal) }
    let sWant = ["你好呀", "[图片]", "[链接] 标题文字\n描述\n某某应用", "[动画表情]", "[表情符号]", "[未识别]", "[视频] 0:15",
                 "[文件] 报告.pdf\n1.2 MB\n微信电脑版", "[聊天记录] 阿青和小张的聊天记录\n阿青：你好\n聊天记录",
                 "这一行一直写到了折行的地方然后接着写完。", "最早的一条"]
    check(sDone.map { $0.content } == sWant, "截图识别：切分消息并整理正文")
    check(sDone.map { guessType($0.content) } == ["text", "image", "link", "sticker", "text", "text", "video", "file", "forward", "text", "text"],
          "截图识别：消息类型")
    check(sDone.map { $0.date.map { fmt.string(from: $0) } ?? "nil" }.prefix(3) == ["2026-12-09 20:56", "2026-12-09 20:55", "2026-12-09 20:50"]
          && sDone[9].date.map { fmt.string(from: $0) } == "2026-12-08 08:05" && sDone[9].name == "很长很长的昵称"
          && sDone[10].date.map { fmt.string(from: $0) } == "2026-12-08 08:00", "截图识别：时间（含和昵称连在一起、头像缺失的情况）")
    check(sDone[5].unread && sDone[5].gapBefore && !sDone[4].gapBefore && sDone[10].conf == 0.3 && sDone[0].conf == 1, "截图识别：未识别标记、缺口位置、置信度")
    let sNames = canonicalNames(sDone)
    check(Array(sNames.prefix(9)) == ["阿青", "小张", "小张", "阿青", "阿青", "阿青", "小张", "小张", "小张"] && sNames[9] == "很长很长的昵称",
          "截图识别：用头像纠正个别识别错或没识别出的昵称")
    let sMsgs = buildOcrMessages(Array(sDone.reversed()), calendar: cal, chatName: "小张", ownName: "阿青")
    check(sMsgs.count == 12 && sMsgs[0].content == "最早的一条" && sMsgs[0].sender == "other" && sMsgs[0].conf == 0.3
          && sMsgs[5].content == "[未识别]" && sMsgs[6].type == "gap" && sMsgs[11].sender == "me" && sMsgs[11].content == "你好呀"
          && sMsgs.map { $0.index } == Array(1...12), "截图识别：生成消息（旧→新，缺口标记在正确的位置）")
    let sCSV = renderCSV(sMsgs)
    check(sCSV.hasPrefix("\u{FEFF}index,time,time_source,sender,sender_name,type,content,ocr_conf\r\n")
          && sCSV.contains(",other,小张,text,最早的一条,0.3\r\n"), "截图识别：CSV 多一列 ocr_conf")

    // 拼接：画一张合成的长图，切成一帧帧，检查每个头像、每张图只被取走一次
    do {
        let W = 560, listH = 583, headPx = Int(kOcrListTop)
        var kinds: [Int] = []       // 0 文字 1 图片 2 卡片
        var tops: [Int] = []
        var heights: [Int] = []
        var yy = 12
        var rs: UInt64 = 7
        for i in 0..<40 {
            let kind = i % 7 == 3 ? 1 : (i % 11 == 5 ? 2 : 0)
            let h = kind == 1 ? 90 + Int(lcg(&rs) % 200) : (kind == 2 ? 160 : 65 + 20 * Int(lcg(&rs) % 4))
            kinds.append(kind)
            tops.append(yy)
            heights.append(h)
            yy += h
        }
        let docH = yy + 30
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var ok = false
        if let cs = CGColorSpace(name: CGColorSpace.sRGB),
           let dctx = CGContext(data: nil, width: W, height: docH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info) {
            func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: (Int, Int, Int)) {
                dctx.setFillColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
                dctx.fill(CGRect(x: x, y: docH - y - h, width: w, height: h))
            }
            fill(0, 0, W, docH, (250, 250, 250))
            for i in 0..<40 {
                let t = tops[i]
                fill(24, t, 34, 34, i % 2 == 0 ? (200, 60, 60) : (60, 60, 200))
                fill(68, t + 3, 30 + Int(lcg(&rs) % 60), 12, (120, 120, 120))
                fill(411, t + 4, 100 + Int(lcg(&rs) % 20), 11, (160, 160, 160))
                if kinds[i] == 0 {
                    for k in 0..<((heights[i] - 45) / 20) { fill(68, t + 23 + 20 * k, 40 + Int(lcg(&rs) % 330), 14, (30, 30, 30)) }
                } else if kinds[i] == 1 {
                    fill(68, t + 24, 120 + Int(lcg(&rs) % 100), heights[i] - 44, (40 + Int(lcg(&rs) % 150), 150, 60))
                } else {
                    fill(68, t + 22, 248, 114, (255, 255, 255))
                    fill(78, t + 36, 150 + Int(lcg(&rs) % 60), 14, (30, 30, 30))
                    fill(78, t + 114, 60, 12, (150, 150, 150))
                }
            }
            if let doc = dctx.makeImage() {
                func frameAt(_ off: Int) -> (Capture, FrameScan)? {
                    let fh = headPx + listH
                    guard let ctx = CGContext(data: nil, width: W, height: fh, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: info) else { return nil }
                    ctx.setFillColor(red: 250.0 / 255, green: 250.0 / 255, blue: 250.0 / 255, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: W, height: fh))
                    ctx.draw(doc, in: CGRect(x: 0, y: fh - (headPx - off) - docH, width: W, height: docH))
                    ctx.fill(CGRect(x: 0, y: fh - headPx, width: W, height: headPx))
                    guard let img = ctx.makeImage(), let bmp = Bitmap(img) else { return nil }
                    let s = scanFrame(bmp, top: headPx, x0: 20, x1: W - 16, avatarX: 20..<60, bg: (250, 250, 250))
                    return (Capture(image: img, bitmap: bmp, origin: .zero, scale: 1), s)
                }
                let col = OcrCollector(scale: 1, width: CGFloat(W))
                col.recognize = false
                var off = 0
                var shiftsOK = true
                if var (cap, scan) = frameAt(0) {
                    col.ingest(cap, scan, bg: (250, 250, 250), final: false)
                    while off + listH < docH {
                        let want = max(40, min(408, col.lastCutLocal - 30, listH - 120))
                        let next = min(off + want, docH - listH)
                        guard let (c2, s2) = frameAt(next) else { shiftsOK = false; break }
                        let m = registerShift(prev: scan, cur: s2, expected: next - off + 7)
                        if m?.shift != next - off { shiftsOK = false }
                        col.docTopPx += next - off
                        off = next
                        cap = c2
                        scan = s2
                        col.ingest(cap, scan, bg: (250, 250, 250), final: off + listH >= docH)
                    }
                    let rows = splitRows(lines: [], avatars: col.avatars, blobs: col.blobs, gapsAt: col.gapsAt, width: CGFloat(W), docEnd: CGFloat(docH))
                    let graphicCounts = rows.map { r in r.blobs.filter { $0.isGraphic }.count }
                    let wantCounts = kinds.map { $0 == 0 ? 0 : 1 }
                    let cardsOK = zip(rows, kinds).allSatisfy { r, k in k != 2 || r.blobs.contains { $0.isGraphic && abs($0.rect.width - 248) <= 2 && $0.fill > 0.95 } }
                    ok = shiftsOK && col.gapsAt.isEmpty && rows.map { Int($0.top) } == tops && graphicCounts == wantCounts && cardsOK
                }
            }
        }
        check(ok, "截图识别：合成长图逐帧拼接后，40 条消息的头像和图块各只取到一次")
    }

    // ── 边采边写 ──
    func rnd(_ s: inout UInt64, _ n: Int) -> Int { return Int(lcg(&s) % UInt64(n)) }
    /// 第 i 条消息的日期行（i 越大越旧）。
    func dateText(_ i: Int) -> String {
        let d = cal.date(byAdding: .minute, value: -i * 7, to: now)!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: d)
        return "\(c.year!)年\(c.month!)月\(c.day!)日 " + String(format: "%02d:%02d", c.hour!, c.minute!)
    }
    let tmpRoot = NSTemporaryDirectory() + "wechat_ui_export_selftest_\(getpid())"
    try? FileManager.default.removeItem(atPath: tmpRoot)
    try? FileManager.default.createDirectory(atPath: tmpRoot, withIntermediateDirectories: true)
    func quietStats(complete: Bool, gaps: Int, steps: Int = 0) -> ExportStats {
        var st = ExportStats(complete: complete, gaps: gaps, steps: steps, started: now, stopReason: "自测", sourceLabel: kOcrSourceLabel, showSenders: true)
        st.quiet = true
        return st
    }

    // 1. 分批取走已确定的消息，和最后一次性切分逐字段相同（随机数据）
    func settleTrial(_ seed: UInt64) -> Bool {
        var s = seed
        let H: CGFloat = 583, W: CGFloat = 560
        var fullLines: [DocLine] = []
        var fullAvatars: [DocAvatar] = []
        var fullBlobs: [InkBlob] = []
        var y = 8 + rnd(&s, 40)
        if rnd(&s, 3) == 0 { fullLines.append(dl("开头之前的残行", 68, 200, CGFloat(max(0, y - 20)))) }
        let n = 12 + rnd(&s, 40)
        var tops: [Int] = []
        for i in 0..<n {
            let top = CGFloat(y)
            tops.append(y)
            let hasAvatar = rnd(&s, 100) >= 12
            if hasAvatar { fullAvatars.append(DocAvatar(y0: top, y1: top + 34, sig: i % 2 == 0 ? sigA : sigB)) }
            if rnd(&s, 100) < 90 { fullLines.append(dl(i % 2 == 0 ? "阿青" : "小张", 68, 100, top + 3, h: 13)) }
            if rnd(&s, 100) >= 4 {
                if rnd(&s, 100) < 12 {
                    // 被识别成很高的一行的日期：它的中心比顶部低很多，会晚到；有头像时它旁边的头像不能提前丢掉
                    fullLines.append(dl(dateText(i), 411, 532, top + CGFloat(2 + rnd(&s, 11)), conf: 0.5, h: CGFloat(40 + rnd(&s, 500))))
                } else {
                    fullLines.append(dl(dateText(i), 411, 532, top + 4, conf: 0.5, h: 12))
                    if !hasAvatar && rnd(&s, 100) < 30 { fullLines.append(dl(dateText(i), 390, 409, top + 4, conf: 0.5, h: 12)) }   // 位置相同的两个开头
                }
            }
            var h = 45
            switch rnd(&s, 10) {
            case 0...6:
                let k = rnd(&s, 5)
                for j in 0..<k { fullLines.append(dl("正文\(i)-\(j)", 68, CGFloat(100 + rnd(&s, 340)), top + 23 + CGFloat(20 * j))) }
                h = 45 + 20 * k
            case 7:
                let ih = 30 + rnd(&s, 900)
                fullBlobs.append(InkBlob(rect: CGRect(x: 68, y: top + 24, width: 140, height: CGFloat(ih)), fill: 1, colorful: 0.4))
                h = ih + 44
            case 8:
                fullBlobs.append(InkBlob(rect: CGRect(x: 68, y: top + 22, width: 248, height: 114), fill: 1, colorful: 0.05))
                fullLines += [dl("卡片\(i)", 78, 200, top + 36, h: 14), dl("某某应用", 96, 150, top + 114, h: 12)]
                h = 160
            default:
                break
            }
            if rnd(&s, 10) == 0 { fullBlobs.append(InkBlob(rect: CGRect(x: 68, y: top + 26, width: 6, height: 12), fill: 1, colorful: 0)) }
            let pitch = rnd(&s, 100) < 15 ? 22 + rnd(&s, 9) : 65
            y += max(pitch, h)
        }
        let docEnd = y + rnd(&s, 30)
        // 采集前沿的各个位置
        var cuts: [Int] = []
        var c = 0
        while c < docEnd {
            c += 30 + rnd(&s, 420)
            // 有时让前沿正好落在某条消息开头的边上（缺口记在前沿的位置上）
            if rnd(&s, 3) == 0, let t = tops.first(where: { $0 >= c }) { c = t + rnd(&s, 9) }
            cuts.append(min(c, docEnd))
        }
        let complete = rnd(&s, 2) == 0
        let col = OcrCollector(scale: 1, width: W)
        col.frameHeightPt = H
        var refLines: [DocLine] = [], refAvatars: [DocAvatar] = [], refBlobs: [InkBlob] = [], refGaps: [CGFloat] = []
        var got: [OcrRow] = []
        var prev = 0
        var idem = true
        for (k, cut) in cuts.enumerated() {
            let lo = CGFloat(prev), hi = CGFloat(cut)
            if k > 0 && rnd(&s, 5) == 0 {
                col.gapsAt.append(lo)
                refGaps.append(lo)
            }
            for l in fullLines where l.midY > lo && l.midY <= hi || (k == 0 && l.midY <= hi) {
                col.lines.append(l)
                refLines.append(l)
            }
            // 头像、图块跨过前沿时被切成两段；头像的一段太矮或太高就检测不到
            for a in fullAvatars {
                let a0 = max(a.y0, lo), a1 = min(a.y1, hi)
                guard a1 > a0, a1 - a0 >= 22, a1 - a0 <= 46 else { continue }
                let piece = DocAvatar(y0: a0, y1: a1, sig: a.sig)
                col.avatars.append(piece)
                refAvatars.append(piece)
            }
            for b in fullBlobs {
                let b0 = max(b.rect.minY, lo), b1 = min(b.rect.maxY, hi)
                guard b1 > b0 else { continue }
                var piece = b
                piece.rect = CGRect(x: b.rect.minX, y: b0, width: b.rect.width, height: b1 - b0)
                col.blobs.append(piece)
                refBlobs.append(piece)
            }
            col.committedPx = cut
            got += col.takeSettled(all: false)
            if !col.takeSettled(all: false).isEmpty { idem = false }
            prev = cut
        }
        if rnd(&s, 6) == 0 {
            col.gapsAt.append(CGFloat(prev))   // 末尾的缺口，后面没有消息了
            refGaps.append(CGFloat(prev))
        }
        got += col.takeSettled(all: true, dropLast: !complete)
        var want = splitRows(lines: refLines, avatars: refAvatars, blobs: refBlobs, gapsAt: refGaps, width: W, docEnd: CGFloat(prev))
        if !complete, !want.isEmpty { want.removeLast() }
        return idem && got == want && col.lines.isEmpty && col.avatars.isEmpty
    }
    var settleFailed: [UInt64] = []
    for seed in 1...300 where !settleTrial(UInt64(seed) &* 7919) { settleFailed.append(UInt64(seed)) }
    check(settleFailed.isEmpty, "边采边写：分批取走已确定的消息，和最后一次性切分逐字段相同（300 份随机数据，失败 \(settleFailed.prefix(5))）")

    // 2. 进度文件：一条消息编码再解码，逐字段相同
    var jr = OcrRow(top: 1.0 / 3.0, bottom: 0.1 + 0.2, avatarSig: (0..<108).map { ($0 * 37) % 256 })
    jr.gapBefore = true
    jr.nameLines = [dl("引号\"反斜杠\\换行\n回车\r制表\t控制\u{1}\u{1F}删除\u{7F}", 68, 123.456789012345, 3.0000000000000004, conf: 0.3)]
    jr.dateLine = dl("2026年12月9日 20:56", 411.25, 532.75, 1e-9, conf: 0.5, h: 12)
    jr.lines = [dl("表情😀👨‍👩‍👧 分隔符\u{2028}\u{2029} 日本語 한글", 68, 440, 1234567.875), dl("", 0, 0, 0, conf: 1.0 / 3.0)]
    var jb = InkBlob(rect: CGRect(x: 68, y: 100.5, width: 248, height: 113.99999999999999), fill: 0.8765432109876543, colorful: 1.0 / 7.0)
    jb.animated = true
    jr.blobs = [jb, InkBlob(rect: CGRect(x: 0, y: 0, width: 6, height: 12), fill: 1, colorful: 0)]
    var jPlain = OcrRow(top: 65, bottom: 130)
    jPlain.lines = [dl("只有正文", 68, 140, 88)]
    func roundTrip(_ r: OcrRow) -> OcrRow? {
        let text = journalRow(r, n: 1)
        guard !text.contains("\n"), let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return nil }
        return parseJournalRow(obj)
    }
    check(roundTrip(jr) == jr && roundTrip(jPlain) == jPlain && roundTrip(sRows[2]) == sRows[2], "进度文件：一条消息写出再读回，逐字段相同（含特殊字符、除不尽的小数、空头像）")

    // 3. 进度文件：末尾写了一半、中间有损坏的行
    do {
        let path = tmpRoot + "/torn.progress.jsonl"
        let header = journalHeader(chatName: "小张", ownName: nil, timeZone: cal.timeZone, started: now, width: 560, scale: 2,
                                   listHeight: 583, since: nil, maxMessages: nil) + "\n"
        let rowTexts = sRows.prefix(5).enumerated().map { journalRow($0.element, n: $0.offset + 1) + "\n" }
        let ck = "{\"t\":\"ckpt\",\"rows\":3,\"gaps\":0}\n"
        let first = header + rowTexts[0] + rowTexts[1] + rowTexts[2] + ck
        let second = rowTexts[3] + rowTexts[4] + "{\"t\":\"ckpt\",\"rows\":5,\"gaps\":1}\n"
        let all = Array((first + second).utf8)
        let firstLen = first.utf8.count
        let r3 = firstLen + rowTexts[3].utf8.count, r4 = r3 + rowTexts[4].utf8.count
        var tornOK = true
        for len in firstLen...all.count {
            FileManager.default.createFile(atPath: path, contents: Data(all[0..<len]))
            guard let jf = JournalFile(path: path) else {
                tornOK = false
                break
            }
            let want = len >= r4 ? 5 : (len >= r3 ? 4 : 3)
            let rows = (0..<jf.rowCount).map { jf.row($0) }
            let wantCkpt = len == all.count ? 5 : 3
            if jf.rowCount != want || jf.badLines != 0 || rows.contains(where: { $0 == nil }) || (jf.lastCkpt?["rows"] as? Int) != wantCkpt
                || (jf.header["chat"] as? String) != "小张" || jf.end != nil || rows.last! != sRows[want - 1] {
                tornOK = false
                break
            }
        }
        check(tornOK, "进度文件：在最后一批的任何位置被截断，读出的都恰好是截断点之前完整的消息")

        // 中间一条消息损坏、另有一行乱码：跳过并计数，结果标成不完整
        var broken = rowTexts
        broken[1] = broken[1].replacingOccurrences(of: "\"gap\":", with: "\"gap\"")
        let damaged = header + broken[0] + broken[1] + "这一行是乱码\n" + broken[2] + "{\"t\":\"end\",\"complete\":true,\"stop_reason\":\"x\",\"gaps\":0,\"steps\":9}\n"
        FileManager.default.createFile(atPath: path, contents: Data(damaged.utf8))
        var damagedOK = false
        if let jf = JournalFile(path: path) {
            let config = JournalExportConfig(chatName: "小张", ownName: "阿青", since: nil, maxMessages: nil, calendar: cal, now: now,
                                             csvPath: tmpRoot + "/damaged.csv", jsonPath: tmpRoot + "/damaged.json", width: 560)
            let code = exportFromJournal(jf, stats: quietStats(complete: true, gaps: 0), config: config, onSuccess: {}, onFailure: { "" })
            let json = (try? String(contentsOfFile: config.jsonPath, encoding: .utf8)) ?? ""
            damagedOK = jf.rowCount == 3 && jf.badLines == 1 && (jf.end?["steps"] as? Int) == 9 && code == 3
                && json.contains("\"complete\": false") && json.contains("\"message_count\": 2")
        }
        check(damagedOK, "进度文件：中间有损坏的行时跳过并计数，导出结果标成不完整")

        // 只有文件头：导出 0 条
        FileManager.default.createFile(atPath: path, contents: Data(header.utf8))
        var emptyOK = false
        if let jf = JournalFile(path: path) {
            let config = JournalExportConfig(chatName: "小张", ownName: nil, since: nil, maxMessages: nil, calendar: cal, now: now,
                                             csvPath: tmpRoot + "/empty.csv", jsonPath: tmpRoot + "/empty.json", width: 560)
            let st = quietStats(complete: true, gaps: 0)
            let code = exportFromJournal(jf, stats: st, config: config, onSuccess: {}, onFailure: { "" })
            var st2 = st
            st2.extra = []
            emptyOK = code == 0 && (try? Data(contentsOf: URL(fileURLWithPath: config.csvPath))) == Data(renderCSV([]).utf8)
                && (try? Data(contentsOf: URL(fileURLWithPath: config.jsonPath)))
                    == Data(renderJSON([], meta: exportMeta(chatName: "小张", now: now, calendar: cal, stats: st2, count: 0)).utf8)
        }
        check(emptyOK, "进度文件：只有文件头时导出 0 条")
    }

    // 4. 昵称纠正的逐条版本和原来的一次性版本结果相同（随机数据，头像特征的差距在聚类阈值附近）
    var canonSeed: UInt64 = 99
    var canonOK = true
    let canonNames = ["阿青", "小张", "老王头", "VeryLongNameOfGroup"]
    for _ in 0..<80 {
        var rows: [ComposedRow] = []
        let count = 10 + rnd(&canonSeed, 50)
        for _ in 0..<count {
            let k = rnd(&canonSeed, 4)
            let noise = rnd(&canonSeed, 7) - 3
            var sig = (0..<108).map { 30 + k * 9 + ($0 % 7) + noise }
            if rnd(&canonSeed, 10) == 0 { sig = [] }
            var name = canonNames[k]
            switch rnd(&canonSeed, 10) {
            case 0: name = ""
            case 1: name = String(name.dropLast()) + "x"
            case 2: name = "乱码" + name
            default: break
            }
            rows.append(ComposedRow(name: name, date: nil, content: "x", conf: 1, avatarSig: sig, gapBefore: false, unread: false))
        }
        let nc = NameCanon()
        let ids = rows.map { nc.add(sig: $0.avatarSig, name: $0.name) }
        nc.seal()
        let got = rows.indices.map { nc.resolve(cluster: ids[$0], name: rows[$0].name) }
        if got != canonicalNames(rows) { canonOK = false }
    }
    check(canonOK, "边采边写：逐条喂入的昵称纠正和一次性处理的结果相同（80 份随机数据）")

    // 5. 逐条写出的文件和整份生成的字符串逐字节相同（各种 --since / --max-messages 组合）
    func legacyFiltered(_ all: [Message], _ since: Date?, _ maxN: Int?) -> [Message] {
        var msgs = all
        if let s = since { msgs = msgs.filter { $0.date == nil || $0.date! >= s } }
        if let m = maxN, msgs.count > m { msgs = Array(msgs.suffix(m)) }
        for i in msgs.indices { msgs[i].index = i + 1 }
        return msgs
    }
    var sinkCase = 0
    func sinkMatches(_ all: [Message], _ since: Date?, _ maxN: Int?, complete: Bool, limit: Bool = false) -> Bool {
        sinkCase += 1
        let base = tmpRoot + "/sink\(sinkCase)"
        var st = quietStats(complete: complete, gaps: all.filter { $0.type == "gap" }.count)
        st.limitReached = limit
        let code = finishExport(msgs: all, stats: st, chatName: "会话\"名", base: base, now: now, calendar: cal,
                                maxMessages: maxN, sinceDate: since, savePartial: {})
        let want = legacyFiltered(all, since, maxN)
        let paths = exportPaths(base: base, date: now)
        let csvOK = (try? Data(contentsOf: URL(fileURLWithPath: paths.csv))) == Data(renderCSV(want).utf8)
        let meta = exportMeta(chatName: "会话\"名", now: now, calendar: cal, stats: st, count: want.count)
        let jsonOK = (try? Data(contentsOf: URL(fileURLWithPath: paths.json))) == Data(renderJSON(want, meta: meta).utf8)
        let leftovers = FileManager.default.fileExists(atPath: paths.csv + ".tmp") || FileManager.default.fileExists(atPath: paths.json + ".tmp")
        return csvOK && jsonOK && !leftovers && code == (complete || limit ? 0 : 3)
    }
    var sinkSeed: UInt64 = 2024
    var sinkOK = true
    for trial in 0..<40 {
        var all: [Message] = []
        let count = trial == 0 ? 0 : rnd(&sinkSeed, 40)
        let ocrLike = trial % 2 == 0
        for i in 0..<count {
            if rnd(&sinkSeed, 8) == 0 {
                all.append(gapMarkerMessage())
                continue
            }
            let d: Date? = rnd(&sinkSeed, 6) == 0 ? nil : cal.date(byAdding: .minute, value: i * 3 - rnd(&sinkSeed, 5), to: now)
            var m = Message(index: 0, time: d.map { isoString($0, cal) } ?? "", timeSource: d != nil ? "exact" : "",
                            sender: ["me", "other", "unknown"][rnd(&sinkSeed, 3)], senderName: ["阿青", "小,张", ""][rnd(&sinkSeed, 3)],
                            type: ["text", "image", "link"][rnd(&sinkSeed, 3)], content: "内容\(i)，带\"引号\"\n和换行", date: d)
            if ocrLike { m.conf = [0.3, 0.5, 1.0][rnd(&sinkSeed, 3)] }
            all.append(m)
        }
        let mid = cal.date(byAdding: .minute, value: count * 3 / 2, to: now)
        let future = cal.date(byAdding: .day, value: 400, to: now)
        for since in [nil, mid, future] {
            for maxN in [nil, 1, 5, max(1, count - 1), count + 10] {
                if !sinkMatches(all, since, maxN, complete: trial % 3 == 0, limit: trial % 5 == 1) { sinkOK = false }
            }
        }
    }
    check(sinkOK, "边采边写：逐条写出的 CSV / JSON 和整份生成的逐字节相同（40 份随机消息 × 15 种筛选组合）")
    // --max-messages 正好切在一条消息和它后面的缺口标记之间：输出以缺口标记开头，和原来一样
    var cutMsgs = [sMsgs[5], gapMarkerMessage(), sMsgs[7]]
    cutMsgs[0].conf = 0.5
    cutMsgs[2].conf = nil
    check(sinkMatches(cutMsgs, nil, 2, complete: false) && legacyFiltered(cutMsgs, nil, 2)[0].type == "gap"
          && sinkMatches(cutMsgs, nil, 1, complete: false) && sinkMatches(Array(cutMsgs.prefix(2)), nil, 1, complete: true)
          && sinkMatches(sMsgs, nil, nil, complete: true),
          "边采边写：--max-messages 切在消息和缺口标记之间、只剩缺口标记（没有 ocr_conf 列）等边界情况")

    // 6. 端到端：合成长图逐帧采集，边采边写到进度文件再生成 CSV / JSON，和一次性处理的结果逐字节相同
    struct SynMsg {
        var top = 0
        var height = 65
        var kind = 0                 // 0 文字 1 图片 2 卡片
        var hasAvatar = true
        var name = ""
        var texts: [(w: Int, text: String)] = []
        var imageH = 0
    }
    struct SynResult {
        var ok = false               // 边采边写和一次性处理逐字节相同
        var code: Int32 = -1
        var journal = ""
        var csv = Data()
        var json = Data()
        var maxPending = 0           // 采集过程中留在内存里的头像数的最大值
        var total = 0
        var gaps = 0
        var msgs: [Message] = []     // 一次性处理得到的消息
        var connected = false        // 增量：和上次的备份接上了
        var nothingNew = false       // 增量：接上了但没有新消息
        var jsonPath = ""
        var notes: [String] = []
    }
    func synDoc(_ n: Int, seed: UInt64, noAvatarEvery: Int = 0, tallAt: [Int: Int] = [:]) -> [SynMsg] {
        var s = seed
        var out: [SynMsg] = []
        var y = 12
        for i in 0..<n {
            var m = SynMsg()
            m.top = y
            m.name = i % 3 == 0 ? "阿青" : "小张"
            if i % 17 == 9 { m.name = "" }                    // 昵称没识别出来
            if i % 23 == 11 { m.name = "小弓" }                // 昵称识别错了一个字
            m.hasAvatar = noAvatarEvery == 0 || i % noAvatarEvery != noAvatarEvery - 1
            m.kind = i % 7 == 3 ? 1 : (i % 11 == 5 ? 2 : 0)
            if let th = tallAt[i] {
                m.kind = 1
                m.imageH = th
                m.height = th + 44
            } else if m.kind == 1 {
                m.imageH = 46 + rnd(&s, 200)
                m.height = m.imageH + 44
            } else if m.kind == 2 {
                m.height = 160
            } else {
                let k = 1 + rnd(&s, 4)
                for j in 0..<k { m.texts.append((w: 40 + rnd(&s, 330), text: "第\(i)条的第\(j)行")) }
                m.height = 45 + 20 * k
            }
            y += m.height
            out.append(m)
        }
        return out
    }
    let synW = 560, synListH = 583
    let synBg = (250, 250, 250)
    /// 把合成的消息画成一张长图。dim 为 true 时所有内容换一套颜色：模拟整幅画面重画过，和之前的截图逐像素对不上，文字不变。
    func synRender(_ msgs: [SynMsg], dim: Bool = false) -> (doc: CGImage, docH: Int)? {
        let W = synW
        let docH = (msgs.last.map { $0.top + $0.height } ?? 0) + 30
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let dctx = CGContext(data: nil, width: W, height: docH, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ c: (Int, Int, Int), keep: Bool = false) {
            let k = dim && !keep ? (min(255, c.0 + 24), max(0, c.1 - 16), min(255, c.2 + 12)) : c
            dctx.setFillColor(red: CGFloat(k.0) / 255, green: CGFloat(k.1) / 255, blue: CGFloat(k.2) / 255, alpha: 1)
            dctx.fill(CGRect(x: x, y: docH - y - h, width: w, height: h))
        }
        fill(0, 0, W, docH, synBg, keep: true)
        for m in msgs {
            let t = m.top
            if m.hasAvatar { fill(24, t, 34, 34, m.name == "阿青" ? (200, 60, 60) : (60, 60, 200)) }
            fill(68, t + 3, 40, 12, (120, 120, 120))
            fill(411, t + 4, 110, 11, (160, 160, 160))
            if m.kind == 0 {
                for (k, tl) in m.texts.enumerated() { fill(68, t + 23 + 20 * k, tl.w, 14, (30, 30, 30)) }
            } else if m.kind == 1 {
                fill(68, t + 24, 160, m.imageH, (90, 150, 60))
            } else {
                fill(68, t + 22, 248, 114, (255, 255, 255), keep: true)
                fill(78, t + 36, 180, 14, (30, 30, 30))
                fill(78, t + 114, 60, 12, (150, 150, 150))
            }
        }
        return dctx.makeImage().map { ($0, docH) }
    }
    /// 列表滚到 off 时的一帧截图（上面带 kOcrListTop 高的窗口头部）。
    func synFrame(_ doc: CGImage, _ docH: Int, _ off: Int) -> (Capture, FrameScan)? {
        let W = synW, headPx = Int(kOcrListTop)
        let fh = headPx + synListH
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: W, height: fh, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(red: 250.0 / 255, green: 250.0 / 255, blue: 250.0 / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: fh))
        ctx.draw(doc, in: CGRect(x: 0, y: fh - (headPx - off) - docH, width: W, height: docH))
        ctx.fill(CGRect(x: 0, y: fh - headPx, width: W, height: headPx))
        guard let img = ctx.makeImage(), let bmp = Bitmap(img) else { return nil }
        let sc = scanFrame(bmp, top: headPx, x0: 20, x1: W - 16, avatarX: 20..<60, bg: synBg)
        return (Capture(image: img, bitmap: bmp, origin: .zero, scale: 1), sc)
    }
    /// 代替系统文字识别：列表滚到 off 时，这一帧里的文字行。
    func synLines(_ msgs: [SynMsg], off: Int, dateShift: Int) -> [OCRLine] {
        var out: [OCRLine] = []
        func add(_ text: String, _ x: Int, _ y: Int, _ w: Int, _ h: Int, _ conf: Float) {
            let mid = CGFloat(y - off) + CGFloat(h) / 2
            if mid > 0 && mid < CGFloat(synListH) {
                out.append(OCRLine(text: text, box: CGRect(x: x, y: y - off, width: w, height: h), confidence: conf))
            }
        }
        for (i, m) in msgs.enumerated() {
            if !m.name.isEmpty { add(m.name, 68, m.top + 3, 40, 12, 1) }
            add(dateText(i - dateShift), 411, m.top + 4, 110, 11, 0.5)
            for (k, tl) in m.texts.enumerated() { add(tl.text, 68, m.top + 23 + 20 * k, tl.w, 14, k == 1 ? 0.3 : 1) }
            if m.kind == 2 {
                add("卡片标题\(i - dateShift)", 78, m.top + 36, 180, 14, 1)
                add("某某应用", 78, m.top + 114, 60, 12, 0.5)
            }
        }
        return out
    }
    var synCount = 0
    /// dateShift：第 i 条消息的日期按第 i − dateShift 条来给（在原有消息上面加了 dateShift 条新的之后，原有消息的日期不变）。
    /// update：做增量，接在这份备份后面。
    func syntheticRun(_ msgs: [SynMsg], stopAfterFrames: Int? = nil, jumpAtFrame: Int? = nil, restartAtFrame: Int? = nil,
                      ownName givenOwnName: String? = nil, maxMessages: Int? = nil, dateShift: Int = 0, update: UpdateBase? = nil,
                      outBase: String? = nil) -> SynResult {
        let ownName = givenOwnName ?? update?.ownName
        synCount += 1
        var res = SynResult()
        res.journal = tmpRoot + "/syn\(synCount).progress.jsonl"
        let W = synW, listH = synListH
        let bgc = synBg
        guard let (doc, docH) = synRender(msgs) else { return res }
        func frameAt(_ off: Int) -> (Capture, FrameScan)? { return synFrame(doc, docH, off) }
        var off = 0
        let col = OcrCollector(scale: 1, width: CGFloat(W))
        col.keepAll = true
        // 代替系统文字识别：按合成版面给出当前这一帧里的文字行
        col.recognizer = { _, _ in synLines(msgs, off: off, dateShift: dateShift) }
        guard let writer = JournalWriter(path: res.journal) else { return res }
        let flusher = JournalFlusher(col: col, writer: writer)
        _ = flusher.writeHeader(journalHeader(chatName: "小张", ownName: ownName, timeZone: cal.timeZone, started: now, width: CGFloat(W), scale: 1,
                                              listHeight: CGFloat(listH), since: nil, maxMessages: maxMessages,
                                              segment: update != nil, updateOf: update?.fileName))
        var updateStop = update.map { UpdateStop(anchor: $0.anchor) }
        col.onNewLine = { l in
            if l.x0 >= CGFloat(W) - kOcrDateWidth, let d = parseOcrDate(l.text, calendar: cal) { updateStop?.see(d) }
        }
        guard var (cap, scan) = frameAt(0) else { return res }
        var frames = 1
        var complete = false
        col.ingest(cap, scan, bg: bgc, final: false)
        _ = flusher.flush(all: false, steps: 0, oldest: nil, lowMatches: 0)
        while true {
            if off + listH >= docH {
                complete = true
                break
            }
            if let stop = stopAfterFrames, frames >= stop { break }
            if let u = updateStop, u.reached { break }
            var next = min(off + max(40, min(408, col.lastCutLocal - 30, listH - 120)), docH - listH)
            if jumpAtFrame == frames { next = min(off + listH + 170, docH - listH) }   // 一步滚过了头，中间有一段没采到
            guard let (c2, s2) = frameAt(next) else { return res }
            if restartAtFrame == frames {
                col.restartAfterGap(s2)                                               // 和上一帧接不上，从当前画面重新开始
            } else {
                col.docTopPx += next - off
            }
            off = next
            cap = c2
            scan = s2
            col.ingest(cap, scan, bg: bgc, final: false)
            _ = flusher.flush(all: false, steps: frames, oldest: nil, lowMatches: 0)
            frames += 1
            res.maxPending = max(res.maxPending, col.avatars.count)
        }
        if complete { col.ingest(cap, scan, bg: bgc, final: true) }
        _ = flusher.flush(all: true, dropLast: !complete, steps: frames, oldest: nil, lowMatches: 0)
        flusher.writeEnd(complete: complete, stopReason: "自测", steps: frames, lowMatches: 0)
        writer.close()
        res.total = col.avatarTotal
        res.gaps = col.gapTotal
        guard let jf = JournalFile(path: res.journal) else { return res }
        var st = quietStats(complete: complete, gaps: col.gapTotal, steps: frames)
        var config = JournalExportConfig(chatName: "小张", ownName: ownName, since: nil, maxMessages: maxMessages, calendar: cal, now: now,
                                         csvPath: tmpRoot + "/syn\(synCount).csv", jsonPath: tmpRoot + "/syn\(synCount).json", width: CGFloat(W))
        if let b = update {
            let nothing = applyUpdate(base: b, journal: jf, reachedBase: complete || (updateStop?.reached ?? false),
                                      outBase: outBase ?? (tmpRoot + "/小张"), config: &config, stats: &st)
            res.connected = st.complete
            res.notes = st.extra
            if nothing {
                res.nothingNew = true
                return res
            }
        }
        res.jsonPath = config.jsonPath
        res.code = exportFromJournal(jf, stats: st, config: config, onSuccess: {}, onFailure: { "" })
        let cmp = compareStreamWithLegacy(col: col, complete: complete, stats: st, config: config)
        res.ok = cmp.same
        res.msgs = cmp.messages
        res.csv = (try? Data(contentsOf: URL(fileURLWithPath: config.csvPath))) ?? Data()
        res.json = (try? Data(contentsOf: URL(fileURLWithPath: config.jsonPath))) ?? Data()
        return res
    }
    // 采到头；两人单聊、不给自己的昵称；内存里留着的头像数不随消息数增长
    let synA = syntheticRun(synDoc(70, seed: 5))
    check(synA.ok && synA.code == 0 && synA.total == 70 && synA.msgs.count == 70 && synA.gaps == 0
          && Set(synA.msgs.map { $0.sender }) == ["me", "other"] && synA.msgs.filter { $0.senderName == "小弓" }.isEmpty,
          "边采边写（合成长图 70 条，采到头）：和一次性处理逐字节相同")
    check(synA.maxPending > 0 && synA.maxPending <= 18, "边采边写：留在内存里的头像数有上限，不随消息数增长（最多 \(synA.maxPending) 个 / 共 \(synA.total) 条）")
    // 没采到头就停下：最后一条丢掉
    let synB = syntheticRun(synDoc(40, seed: 6), stopAfterFrames: 6)
    check(synB.ok && synB.code == 3 && synB.msgs.count > 5 && synB.msgs.count < 40, "边采边写（中途停下）：和一次性处理逐字节相同")
    // 两种缺口：一步滚过了头；和上一帧接不上后重新开始
    let synC = syntheticRun(synDoc(45, seed: 7), jumpAtFrame: 3, restartAtFrame: 7, ownName: "阿青")
    check(synC.ok && synC.gaps == 2 && synC.msgs.filter { $0.type == "gap" }.count == 2, "边采边写（两种缺口）：和一次性处理逐字节相同，缺口标记各在其位")
    let synC2 = syntheticRun(synDoc(45, seed: 7), jumpAtFrame: 3, restartAtFrame: 7, ownName: "阿青", maxMessages: 9)
    check(synC2.ok && synC2.code == 0 && synC2.msgs.count == 9, "边采边写（有缺口 + --max-messages）：和一次性处理逐字节相同")
    // 比一屏还高的图（没有空白带可切）；头像和背景同色、只能靠日期行开头的消息
    let synD = syntheticRun(synDoc(26, seed: 8, tallAt: [4: 1000, 15: 640]))
    check(synD.ok && synD.msgs.count == 26 && synD.msgs.filter { $0.type == "image" }.count >= 2, "边采边写（比一屏还高的图）：和一次性处理逐字节相同")
    let synE = syntheticRun(synDoc(36, seed: 9, noAvatarEvery: 5))
    check(synE.ok && synE.msgs.count == 36 && synE.total < 36, "边采边写（头像检测不到、靠日期行开头）：和一次性处理逐字节相同")
    // 折行边界要看全部消息：较新的消息里有一行停在临界位置，很旧的消息里有一行更长，把折行边界顶高，
    // 于是较新那条的两行应当是换行而不是接在一起。采集时就把正文定稿的做法过不了这一条。
    var wrapDoc = synDoc(30, seed: 10)
    for i in wrapDoc.indices where wrapDoc[i].kind == 0 {
        wrapDoc[i].texts = wrapDoc[i].texts.map { (w: min($0.w, 300), text: $0.text) }
    }
    wrapDoc[1].texts = [(w: 332, text: "停在临界位置的一行"), (w: 60, text: "下一行")]
    wrapDoc[1].height = 85
    wrapDoc[26].texts = [(w: 402, text: "很旧的一条里特别长的一行")]
    wrapDoc[26].height = 65
    var yy2 = 12
    for i in wrapDoc.indices {
        wrapDoc[i].top = yy2
        yy2 += wrapDoc[i].height
    }
    let synF = syntheticRun(wrapDoc)
    let wrapped = synF.msgs.first { $0.content.hasPrefix("停在临界位置的一行") }?.content ?? ""
    check(synF.ok && wrapped == "停在临界位置的一行\n下一行", "边采边写（折行边界由更旧的消息决定）：和一次性处理逐字节相同")

    // 7. recover：从留下的进度文件生成的结果和正常收尾相同；没有结束标记时只是标成不完整
    var recoverCode: Int32 = -1
    func recovered(_ journal: String, _ tag: String) -> (csv: Data, json: [String])? {
        let dir = tmpRoot + "/" + tag
        let code = runRecover(Args(["x", "recover", journal, "--out", dir, "--quiet"]))
        recoverCode = code
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        guard code == 0 || code == 3, let c = files.first(where: { $0.hasSuffix(".csv") }), let j = files.first(where: { $0.hasSuffix(".json") }),
              let csv = try? Data(contentsOf: URL(fileURLWithPath: dir + "/" + c)),
              let json = try? String(contentsOfFile: dir + "/" + j, encoding: .utf8) else { return nil }
        return (csv, json.components(separatedBy: "\n").filter { !$0.contains("\"exported_at\"") })
    }
    let synJSON = (String(data: synA.json, encoding: .utf8) ?? "").components(separatedBy: "\n").filter { !$0.contains("\"exported_at\"") }
    let rec1 = recovered(synA.journal, "rec1")
    check(rec1 != nil && recoverCode == 0 && rec1!.csv == synA.csv && rec1!.json == synJSON, "recover：从进度文件生成的结果和正常收尾相同")
    let journalText = (try? String(contentsOfFile: synA.journal, encoding: .utf8)) ?? ""
    let noEnd = journalText.components(separatedBy: "\n").filter { !$0.hasPrefix("{\"t\":\"end\"") }.joined(separator: "\n")
    FileManager.default.createFile(atPath: tmpRoot + "/killed.progress.jsonl", contents: Data(noEnd.utf8))
    let rec2 = recovered(tmpRoot + "/killed.progress.jsonl", "rec2")
    let diff2 = rec2.map { r in zip(r.json, synJSON).filter { $0.0 != $0.1 }.map { $0.0 } } ?? []
    check(rec2 != nil && recoverCode == 3 && rec2!.csv == synA.csv && rec2!.json.count == synJSON.count && diff2 == ["  \"complete\": false,"],
          "recover：进程被杀留下的进度文件（没有结束标记）也能恢复，只是标成不完整")
    // 退出码：没采到头时，被中断的是 3，按 --max-messages / --since 停下的是 0
    let stoppedText = (try? String(contentsOfFile: synB.journal, encoding: .utf8)) ?? ""
    _ = recovered(synB.journal, "rec3")
    let interruptedCode = recoverCode
    FileManager.default.createFile(atPath: tmpRoot + "/limit.progress.jsonl",
                                   contents: Data(stoppedText.replacingOccurrences(of: "\"complete\":false,\"limit\":false", with: "\"complete\":false,\"limit\":true").utf8))
    _ = recovered(tmpRoot + "/limit.progress.jsonl", "rec4")
    check(stoppedText.contains("\"complete\":false,\"limit\":false") && interruptedCode == 3 && recoverCode == 0,
          "退出码：没采到头时，被中断是 3，按 --max-messages / --since 停下是 0")
    // 再恢复一次不覆盖前一次的结果
    _ = recovered(synA.journal, "rec1")
    check(((try? FileManager.default.contentsOfDirectory(atPath: tmpRoot + "/rec1")) ?? []).filter { $0.contains("_recovered") }.count == 2,
          "recover：目标文件已存在时另起名字，不覆盖")
    check(Args(["x", "recover", "a b.jsonl", "--out", "d", "--keep-progress"]).positional == ["a b.jsonl"]
          && Args(["x", "export", "--out", "d", "--keep-progress"]).flags.contains("keep-progress"), "命令行：位置参数和新开关")
    // ── 增量备份（--update）──
    func um(_ minute: Int, _ text: String, _ type: String = "text", dated: Bool = true) -> Message {
        let d = cal.date(byAdding: .minute, value: minute, to: now)!
        return Message(index: 0, time: dated ? isoString(d, cal) : "", timeSource: dated ? "exact" : "", sender: "other", senderName: "小张",
                       type: type, content: text, date: dated ? d : nil)
    }
    func sameMsgs(_ a: [Message], _ b: [Message]) -> Bool {
        return a.count == b.count && zip(a, b).allSatisfy { csvLine($0, withConf: true) == csvLine($1, withConf: true) && $0.date == $1.date }
    }
    func writeExport(_ path: String, _ msgs: [Message], chat: String, extra: [(String, String)] = [], numbered: Bool = true) {
        var out = msgs
        if numbered {
            let first = Int(extra.first { $0.0 == "first_index" }?.1 ?? "1") ?? 1
            for i in out.indices { out[i].index = first + i }
        }
        var st = quietStats(complete: true, gaps: 0)
        st.metaExtra = extra
        let meta = exportMeta(chatName: chat, now: now, calendar: cal, stats: st, count: out.count)
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: Data(renderJSON(out, meta: meta).utf8))
    }
    // 一段 60 条的对话：每分钟一到两条，夹着图片和动画表情；相邻两条的正文差别很大（不会被当成同一条的两次识别结果）
    let talkWords = ["今天天气", "晚上吃饭", "周末爬山", "项目进度", "电影不错", "记得带伞", "路上堵车"]
    var talk: [Message] = []
    for i in 0..<60 {
        if i == 20 {
            talk.append(um(i * 2 / 3, "[动画表情]", "sticker"))
        } else if i == 33 {
            talk.append(um(i * 2 / 3, "[图片]", "image"))
        } else {
            talk.append(um(i * 2 / 3, "第\(i)句话，内容是" + talkWords[i % 7] + talkWords[(i * 3 + 1) % 7] + "\(i * 7919 % 1000)"))
        }
    }
    let oldTalk = Array(talk[0..<40])

    // 1. 对齐
    let al1 = alignWithPrevious(old: oldTalk, new: Array(talk[15..<60]))
    check(al1.connected && al1.cut == 25 && al1.matched == 25 && al1.overlapOld == 25 && al1.unmatchedOldTail == 0 && al1.unmatchedOverlap == 0,
          "增量对齐：两次采集完全相同时，接点正好在上次备份的最后一条之后")
    var noisy = Array(talk[15..<60])
    noisy[3].content = noisy[3].content.replacingOccurrences(of: "内容", with: "内客")           // 错一个字
    noisy[10].content = noisy[10].content.replacingOccurrences(of: "，", with: "，\n ")          // 折行位置不同
    noisy[24].content = noisy[24].content.replacingOccurrences(of: "话", with: "活")             // 上次备份的最后一条错一个字
    noisy[5] = um(20 * 2 / 3, "[图片]", "image")                                                // 动画表情被认成了图片
    noisy[18].senderName = "小弓"                                                               // 昵称不参与比对
    let al2 = alignWithPrevious(old: oldTalk, new: noisy)
    check(al2.connected && al2.cut == 25 && al2.matched == 25, "增量对齐：错一两个字、折行位置不同、动画表情和图片互换、昵称不同，接点不变")
    let al3 = alignWithPrevious(old: Array(talk[0..<38]) + [um(40, "好的"), um(40, "好的")],
                                new: Array(talk[20..<38]) + [um(40, "好的"), um(40, "好的"), um(40, "好的"), um(41, "行")])
    check(al3.connected && al3.cut == 20, "增量对齐：边界那一分钟连着几条相同的短消息，多出来的那条算新增")
    let fresh2 = [um(100, "新来的第一条"), um(101, "新来的第二条")]
    let al4 = alignWithPrevious(old: oldTalk, new: Array(talk[10..<37]) + fresh2)
    check(al4.connected && al4.cut == 27 && al4.unmatchedOldTail == 3, "增量对齐：上次备份的最后 3 条之后被撤回，仍然接得上，并报出没对上的条数")
    let al5 = alignWithPrevious(old: oldTalk, new: Array(talk[10..<29]) + fresh2)
    check(!al5.connected && !al5.reason.isEmpty, "增量对齐：上次备份的最后 10 条以上都找不到时，不算接上")
    let al6 = alignWithPrevious(old: oldTalk, new: Array(talk[10..<30]) + Array(talk[31..<40]) + fresh2)
    check(al6.connected && al6.cut == 29 && al6.matched == 29 && al6.overlapOld == 30 && al6.unmatchedOldTail == 0, "增量对齐：上次备份中间有一条之后被撤回")
    var undatedOld = oldTalk
    undatedOld[35].date = nil
    undatedOld[39].date = nil
    var undatedNew = Array(talk[15..<40]) + fresh2
    undatedNew[7].date = nil
    let al7 = alignWithPrevious(old: undatedOld, new: undatedNew)
    check(al7.connected && al7.cut == 25, "增量对齐：有的消息没读出时间")
    let unrelated = (15..<60).map { um($0 * 2 / 3, "完全是另一个会话里的内容\($0 * 31 % 977)") }
    let al8 = alignWithPrevious(old: oldTalk, new: unrelated)
    let al9 = alignWithPrevious(old: oldTalk, new: (0..<30).map { um(500 + $0, "很久以后的消息\($0)") })
    check(!al8.connected && !al9.connected, "增量对齐：不相干的两段、采集没到上次备份的位置，都不算接上")
    let al10 = alignWithPrevious(old: oldTalk, new: Array(talk[10..<40]))
    check(al10.connected && al10.cut == 30, "增量对齐：没有新增时，接点在新采集的最后")
    let al11 = alignWithPrevious(old: Array(talk[0..<2]), new: Array(talk[0..<2]) + fresh2)
    check(al11.connected && al11.cut == 2, "增量对齐：上次备份只有两条消息")
    let al12 = alignWithPrevious(old: Array(talk[0..<39]) + [um(40, "好")], new: Array(talk[20..<39]) + [um(40, "好"), um(40, "嗯")])
    let al13 = alignWithPrevious(old: Array(talk[0..<39]) + [um(40, "哈")], new: Array(talk[20..<39]) + [um(40, "嗯")])
    check(al12.connected && al12.cut == 20 && al13.connected && al13.cut == 19 && al13.unmatchedOldTail == 1,
          "增量对齐：一个字的消息要求完全相同（上次的最后一条被撤回、同一分钟来了另一条一个字的消息，不会被当成同一条）")
    let al14 = alignWithPrevious(old: oldTalk, new: Array(talk[38..<40]) + fresh2)
    var sparse = unrelated
    sparse[2] = talk[5]
    sparse[20] = talk[22]
    sparse[40] = talk[38]
    let al15 = alignWithPrevious(old: oldTalk, new: sparse)
    check(!al14.connected && al14.matched == 2 && !al15.connected && al15.matched == 3,
          "增量对齐：只对上两条、或者对上的几条隔得很远，都不算接上")
    // 上次备份末尾那一分钟里有 100 条消息：对齐范围自动放宽
    func burstText(_ i: Int) -> String {
        return "第\(i)条" + String(i &* 2654435761 % 1000000007) + String((i + 11) &* 40503 % 999983)
    }
    let burstNew = (0..<25).map { um(-30 + $0, "更早的" + burstText($0 + 500)) } + (0..<100).map { um(0, burstText($0)) }
        + (0..<5).map { um(3 + $0, "之后的" + burstText($0 + 900)) }
    let burstOld = Array(burstNew[85..<125])
    let burstUse = updateHeadCount(dates: burstNew.map { $0.date }, anchor: now)
    let al16 = alignWithPrevious(old: burstOld, new: Array(burstNew.prefix(burstUse)))
    check(burstUse == 130 && al16.connected && al16.cut == 125 && !alignWithPrevious(old: burstOld, new: Array(burstNew.prefix(80))).connected
          && updateHeadCount(dates: Array(talk[15..<60]).map { $0.date }, anchor: talk[37].date!) == 45
          && updateHeadCount(dates: (0..<300).map { um($0, "x").date }, anchor: now) == 80
          && updateHeadCount(dates: (0..<300).map { um($0, "x").date }, anchor: um(100, "x").date!) == 113
          && updateHeadCount(dates: [nil, nil], anchor: now) == 2,
          "增量对齐：上次备份末尾那一分钟里消息特别多时，参与对齐的范围自动放宽")
    let k1 = "一二三四五六七八九十"
    check(!sameForAlign(um(5, k1), k1, um(6, k1), k1) && sameForAlign(um(5, k1), k1, um(5, "一二三四五六七八九拾"), "一二三四五六七八九拾")
          && !sameForAlign(um(5, k1), k1, um(5, "一二三四五六甲乙丙丁"), "一二三四五六甲乙丙丁")
          && sameForAlign(um(5, "[图片]", "image"), "[图片]", um(5, "[动画表情]", "sticker"), "[动画表情]")
          && alignText(um(0, "a b\n c\t d")) == "abcd",
          "增量对齐：单条比较的规则（同一分钟、正文三成以内的差异、图片类互认、去掉空白）")

    // 2. 性质测试：随机对话随机切成「上次备份 + 之后新增」，重新采集的那份带扰动，接点必须正好在切口上
    func perturbed(_ m: Message, _ s: inout UInt64) -> Message {
        var out = m
        switch rnd(&s, 16) {
        case 0:
            if m.type == "sticker" {
                out.type = "image"
                out.content = "[图片]"
            } else if m.type == "image" {
                out.type = "sticker"
                out.content = "[动画表情]"
            }
        case 1:
            if m.type == "text" && m.content.count >= 4 {
                var chars = Array(m.content)
                chars[rnd(&s, chars.count)] = "错"
                out.content = String(chars)
            }
        case 2:
            if m.type == "text" && m.content.count >= 6 {
                var chars = Array(m.content)
                chars.insert("\n", at: 1 + rnd(&s, chars.count - 1))
                out.content = String(chars)
            }
        default:
            break
        }
        return out
    }
    var propFailed: [Int] = []
    for trial in 0..<300 {
        var s = UInt64(trial) &* 104729 &+ 17
        let count = 30 + rnd(&s, 150)
        var stream: [Message] = []
        var minute = 0
        for i in 0..<count {
            if rnd(&s, 4) != 0 { minute += rnd(&s, 3) }      // 同一分钟里常有好几条
            switch rnd(&s, 12) {
            case 0: stream.append(um(minute, "[图片]", "image"))
            case 1: stream.append(um(minute, "[动画表情]", "sticker"))
            case 2: stream.append(um(minute, ["好", "嗯", "好的", "哈哈", "行"][rnd(&s, 5)]))
            case 3: stream.append(um(minute, "这一条没读出时间，编号\(i * 7 + 3)", dated: false))
            default: stream.append(um(minute, "消息\(i)：" + String(repeating: "内容", count: 1 + rnd(&s, 8)) + "\(rnd(&s, 100000))"))
            }
        }
        let split = 1 + rnd(&s, count - 1)
        let start = max(0, split - (22 + rnd(&s, 40)))
        var reread = Array(stream[start...])
        for k in reread.indices { reread[k] = perturbed(reread[k], &s) }
        let ar = alignWithPrevious(old: Array(stream[max(0, split - kUpdateTailCount)..<split]), new: Array(reread.prefix(kUpdateHeadCount)))
        if !(ar.connected && ar.cut == split - start) { propFailed.append(trial) }
    }
    check(propFailed.isEmpty, "增量对齐（300 份随机对话）：上次备份 + 增量 恰好等于完整的对话，不重不漏（失败 \(propFailed.prefix(5))）")

    // 3. 读上次导出的末尾
    let updDir = tmpRoot + "/updfiles"
    var exported: [Message] = []
    for i in 0..<100 {
        var m = um(i, i == 97 ? "带\"引号\"、\\反斜杠\n和换行，逗号, {花括号} [方括号]" : "正文\(i)")
        if i == 5 {
            m.sender = "me"
            m.senderName = "阿青"
        }
        if i % 3 == 0 { m.conf = 0.5 }
        exported.append(m)
        if i == 95 || i == 99 { exported.append(gapMarkerMessage()) }
    }
    for i in exported.indices { exported[i].index = i + 1 }
    writeExport(updDir + "/a.json", exported, chat: "小张")
    let rdA = readExportFile(path: updDir + "/a.json", tailCount: 40)
    let rawA = (try? Data(contentsOf: URL(fileURLWithPath: updDir + "/a.json"))) ?? Data()
    let rdWhole = readExportWhole(rawA, tailCount: 40)
    check(rdA != nil && sameMsgs(rdA!.tail, Array(exported.suffix(42))) && rdA!.lastIndex == 102 && rdA!.ownName == "阿青"
          && (rdA!.meta["chat"] as? String) == "小张" && (rdA!.meta["message_count"] as? Int) == 102
          && readExportByLines(rawA, tailCount: 40) != nil
          && rdWhole != nil && sameMsgs(rdWhole!.tail, rdA!.tail) && rdWhole!.lastIndex == 102 && rdWhole!.ownName == "阿青",
          "增量：按行读出上次导出的末尾（含特殊字符、缺口标记；自己的昵称在更前面也能找到），和整份解析的结果相同")
    // 被别的工具重新排过版的 JSON：按行读不了，退回整份解析
    if let obj = try? JSONSerialization.jsonObject(with: rawA), let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
        FileManager.default.createFile(atPath: updDir + "/pretty.json", contents: pretty)
    }
    let rdPretty = readExportFile(path: updDir + "/pretty.json", tailCount: 40)
    let rawPretty = (try? Data(contentsOf: URL(fileURLWithPath: updDir + "/pretty.json"))) ?? Data()
    check(readExportByLines(rawPretty, tailCount: 40) == nil && rdPretty != nil && sameMsgs(rdPretty!.tail, rdA!.tail) && rdPretty!.lastIndex == 102,
          "增量：JSON 被重新排过版时退回整份解析")
    writeExport(updDir + "/one.json", [um(3, "只有一条")], chat: "小张")
    writeExport(updDir + "/none.json", [], chat: "小张")
    let rdOne = readExportFile(path: updDir + "/one.json", tailCount: 40)
    let rdNone = readExportFile(path: updDir + "/none.json", tailCount: 40)
    check(rdOne?.tail.count == 1 && rdOne?.lastIndex == 1 && rdOne?.ownName == nil && rdNone != nil && rdNone!.tail.isEmpty && rdNone!.lastIndex == 0
          && loadUpdateBase(path: updDir + "/none.json") == nil && loadUpdateBase(path: updDir + "/one.json")?.tail.count == 1
          && loadUpdateBase(path: updDir + "/不存在.json") == nil,
          "增量：只有一条消息、一条都没有的导出")
    check(parseISOTime("2026-12-09T20:56:00+08:00") != nil && parseISOTime("2026-12-09T20:56:00+08:00") == parseISOTime("2026-12-09T07:56:00-05:00")
          && parseISOTime(isoString(now, cal)) == now && parseISOTime("") == nil && parseISOTime("乱写的") == nil,
          "增量：时间按绝对时刻比较，时区写法不同的同一时刻算相同")

    // 4. 选哪一份当基准；增量文件成链
    let pickDir = tmpRoot + "/updpick"
    let chain1 = (0..<50).map { um($0, "第一份里的第\($0)条") }
    let chain2 = (0..<5).map { um(60 + $0, "增量里的第\($0)条") }
    writeExport(pickDir + "/小张_20261201.json", chain1, chat: "小张")
    writeExport(pickDir + "/小张_20261204_update2.json", chain2, chat: "小张",
                extra: [("update_of", jsonString("小张_20261201.json")), ("first_index", "51")])
    writeExport(pickDir + "/小张_part-101010_20261205.json", (0..<8).map { um(200 + $0, "分段文件\($0)") }, chat: "小张")
    writeExport(pickDir + "/小张_recovered_20261203.json", (0..<30).map { um($0, "恢复出来的\($0)") }, chat: "小张")
    writeExport(pickDir + "/小张_工作_20261206.json", (0..<8).map { um(300 + $0, "另一个会话\($0)") }, chat: "小张_工作")
    writeExport(pickDir + "/小张_20261207.json", (0..<8).map { um(400 + $0, "文件名一样但会话名不同\($0)") }, chat: "别人")
    FileManager.default.createFile(atPath: pickDir + "/小张_20261208.json", contents: Data("这不是 JSON".utf8))
    let picked = findUpdateBase(outDir: pickDir, chatName: "小张")
    check(picked?.fileName == "小张_20261204_update2.json" && picked?.lastIndex == 55 && picked?.tail.count == 40
          && picked?.tail.first?.content == "第一份里的第15条" && picked?.tail.last?.content == "增量里的第4条"
          && findUpdateBase(outDir: pickDir, chatName: "小张_工作")?.fileName == "小张_工作_20261206.json"
          && findUpdateBase(outDir: pickDir, chatName: "没有这个会话") == nil,
          "增量：在全量、分段、恢复出来的、别的会话的文件里选对基准；增量文件不足 40 条时顺着链往前补")
    // 从主聊天窗口采集的导出（时间是近似值）不能当基准：自动找时跳过，明确指定时报错
    var approx = (0..<8).map { um(600 + $0, "主窗口采的\($0)") }
    for i in approx.indices { approx[i].timeSource = "separator" }
    writeExport(pickDir + "/小张_20261209.json", approx, chat: "小张")
    check(findUpdateBase(outDir: pickDir, chatName: "小张")?.fileName == "小张_20261204_update2.json"
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update-from", pickDir + "/小张_20261209.json"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }(),
          "增量：从主聊天窗口采集的导出（时间是近似值）不当基准")
    // 会话名是兜底的 chat（没读出窗口标题）时不自动找：目录里叫 chat_… 的文件可能是任何一个会话的
    writeExport(pickDir + "/chat_20261202.json", (0..<8).map { um(700 + $0, "不知道是哪个会话的\($0)") }, chat: "chat")
    check(findUpdateBase(outDir: pickDir, chatName: "chat") != nil
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update"]), outDir: pickDir, chatName: "chat") { return true } else { return false } }()
          && { if case .base = resolveUpdateBase(Args(["x", "export", "--update-from", pickDir + "/chat_20261202.json"]), outDir: pickDir, chatName: "chat") { return true } else { return false } }(),
          "增量：没读出会话名时不自动找上次的导出，只接受 --update-from")
    writeExport(pickDir + "/小张_20261201.json", Array(chain1.prefix(49)), chat: "小张")   // 上一份被别的导出覆盖了，序号接不上
    check(loadUpdateBase(path: pickDir + "/小张_20261204_update2.json")?.tail.count == 5, "增量：链上的上一份序号接不上时不再往前补")
    check(isUpdateBaseName("小张_20261201.json", chatName: "小张") && isUpdateBaseName("小张_recovered2_20261201.json", chatName: "小张")
          && isUpdateBaseName("小张_20261201_update.json", chatName: "小张") && isUpdateBaseName("小张_20261201_update12.json", chatName: "小张")
          && isUpdateBaseName("a.b(c)_20261201.json", chatName: "a.b(c)")
          && !isUpdateBaseName("小张_part-101010_20261205.json", chatName: "小张") && !isUpdateBaseName("小张_工作_20261206.json", chatName: "小张")
          && !isUpdateBaseName("小张_20261201.csv", chatName: "小张") && !isUpdateBaseName("小张_2026120.json", chatName: "小张")
          && !isUpdateBaseName("x小张_20261201.json", chatName: "小张") && !isUpdateBaseName("小张_update.progress.jsonl", chatName: "小张")
          && !isUpdateBaseName("aXb(c)_20261201.json", chatName: "a.b(c)"),
          "增量：哪些文件名算这个会话的导出")

    // 5. 停止规则和锚点
    var stopRule = UpdateStop(anchor: now)
    stopRule.see(cal.date(byAdding: .year, value: -3, to: now)!)            // 一条日期被识别成三年前
    stopRule.see(now)
    stopRule.see(cal.date(byAdding: .minute, value: 5, to: now)!)
    let oneBogus = stopRule.reached || stopRule.older != 1
    for k in 1...20 { stopRule.see(cal.date(byAdding: .minute, value: -k, to: now)!) }
    let at21 = stopRule.reached
    stopRule.see(cal.date(byAdding: .minute, value: -30, to: now)!)
    check(!oneBogus && !at21 && stopRule.reached, "增量：数到 22 条比上次备份更早的消息才停，一条日期识别错不会提前停")
    var futureTail = (0..<40).map { um($0, "正常的第\($0)条") }
    let bogus = cal.date(byAdding: .year, value: 2, to: now)!
    futureTail[39].date = bogus
    futureTail[39].time = isoString(bogus, cal)
    writeExport(updDir + "/future.json", futureTail, chat: "小张")
    check(loadUpdateBase(path: updDir + "/future.json")?.anchor == futureTail[37].date, "增量：上次备份最后一条的日期错到两年后，锚点时间不受影响")
    check({ if case .none = resolveUpdateBase(Args(["x", "export"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "--since", "2026-01-01"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "--max-messages", "5"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "旧文件.json"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "--from-current"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "--verify-stream"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update", "--source", "main"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .base = resolveUpdateBase(Args(["x", "export", "--update", "--source", "ocr"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update"]), outDir: pickDir, chatName: "chat") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update"]), outDir: pickDir, chatName: "没有这个会话") { return true } else { return false } }()
          && { if case .failed = resolveUpdateBase(Args(["x", "export", "--update-from", pickDir + "/没有.json"]), outDir: pickDir, chatName: "小张") { return true } else { return false } }()
          && { if case .base(let b) = resolveUpdateBase(Args(["x", "export", "--update"]), outDir: pickDir, chatName: "小张") { return b.lastIndex == 55 } else { return false } }()
          && { if case .base(let b) = resolveUpdateBase(Args(["x", "export", "--update-from", pickDir + "/小张_recovered_20261203.json"]), outDir: pickDir, chatName: "小张") { return b.lastIndex == 30 } else { return false } }(),
          "增量：--update / --update-from 的参数检查")
    check(exportArgsProblem(Args(["x", "export"])) == nil && exportArgsProblem(Args(["x", "export", "--update"])) == nil
          && exportArgsProblem(Args(["x", "export", "--since", "2026-01-01", "--max-messages", "20"])) == nil
          && exportArgsProblem(Args(["x", "export", "--update", "--since", "2026-01-01"])) != nil
          && exportArgsProblem(Args(["x", "export", "--update-from", pickDir + "/没有.json"])) != nil
          && exportArgsProblem(Args(["x", "export", "--since", "去年"])) != nil
          && exportArgsProblem(Args(["x", "export", "--max-messages", "0"])) != nil
          && exportArgsProblem(Args(["x", "export", "--max-messages", "abc"])) != nil,
          "参数：不碰微信就能发现的问题在最前面检查")

    // 6. 消息都在内存里的收尾（直接读界面模式走这条路）
    do {
        let dir = tmpRoot + "/updmem"
        writeExport(dir + "/小张_20261201.json", oldTalk, chat: "小张")
        func updateFiles() -> [String] {
            return ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") && $0 != "小张_20261201.json" }.sorted()
        }
        var memOK = false
        if let b = loadUpdateBase(path: dir + "/小张_20261201.json") {
            let st = quietStats(complete: false, gaps: 1)
            // 新采集：上次备份的后 28 条 + 一个缺口标记 + 20 条新的
            let captured = Array(talk[12..<40]) + [gapMarkerMessage()] + Array(talk[40..<60])
            let c1 = finishUpdate(msgs: captured, base: b, reachedBase: true, stats: st, chatName: "小张", outBase: dir + "/小张", now: now, calendar: cal,
                                  partialPath: dir + "/小张.partial.jsonl", savePartial: {})
            let f1 = updateFiles()
            let r1 = f1.first.flatMap { readExportFile(path: dir + "/" + $0, tailCount: 100) }
            var want = [gapMarkerMessage()] + Array(talk[40..<60])
            for i in want.indices { want[i].index = 41 + i }
            let first = c1 == 0 && f1.count == 1 && f1[0].hasSuffix("_update.json") && r1 != nil && sameMsgs(r1!.tail, want)
                && (r1!.meta["first_index"] as? Int) == 41 && (r1!.meta["update_of"] as? String) == "小张_20261201.json"
                && (r1!.meta["complete"] as? Bool) == true && (r1!.meta["gaps"] as? Int) == 1 && (r1!.meta["message_count"] as? Int) == 21
            // 没有新增：不写文件
            let c2 = finishUpdate(msgs: Array(talk[12..<40]), base: b, reachedBase: true, stats: st, chatName: "小张", outBase: dir + "/小张", now: now,
                                  calendar: cal, partialPath: dir + "/小张.partial.jsonl", savePartial: {})
            let none = c2 == 0 && updateFiles() == f1
            // 接不上：写成分段文件，退出码 3
            let c3 = finishUpdate(msgs: unrelated, base: b, reachedBase: true, stats: st, chatName: "小张", outBase: dir + "/小张", now: now,
                                  calendar: cal, partialPath: dir + "/小张.partial.jsonl", savePartial: {})
            let f3 = updateFiles().filter { $0.contains("_part-") }
            let r3 = f3.first.flatMap { readExportFile(path: dir + "/" + $0, tailCount: 100) }
            let part = c3 == 3 && f3.count == 1 && r3 != nil && r3!.tail.count == unrelated.count && r3!.tail.first?.index == 1
                && (r3!.meta["complete"] as? Bool) == false && r3!.meta["update_of"] == nil
                && findUpdateBase(outDir: dir, chatName: "小张")?.fileName == f1.first
            memOK = first && none && part
        }
        check(memOK, "增量（消息在内存里的收尾）：只写出新增的、序号接上；没有新增不写文件；接不上写成分段文件且不会被当成基准")
    }

    // 7. 端到端：合成长图上先全量、再增量
    func withNewer(_ old: [SynMsg], _ n: Int, seed: UInt64, tag: String, onlyName: String? = nil) -> [SynMsg] {
        var fresh = synDoc(n, seed: seed)
        for i in fresh.indices {
            fresh[i].texts = fresh[i].texts.map { (w: $0.w, text: tag + $0.text) }
            if let nm = onlyName { fresh[i].name = nm }
        }
        var all = fresh + old
        var y = 12
        for i in all.indices {
            all[i].top = y
            y += all[i].height
        }
        return all
    }
    func increment(_ r: SynResult) -> [Message] {
        return readExportFile(path: r.jsonPath, tailCount: 100_000)?.tail ?? []
    }
    let e2eDir = tmpRoot + "/upd"
    try? FileManager.default.createDirectory(atPath: e2eDir, withIntermediateDirectories: true)
    let docA = synDoc(70, seed: 5)
    FileManager.default.createFile(atPath: e2eDir + "/小张_20261201.json", contents: synA.json)
    let baseA = loadUpdateBase(path: e2eDir + "/小张_20261201.json")
    check(baseA != nil && baseA!.lastIndex == 70 && baseA!.tail.count == 40 && baseA!.ownName == "阿青" && baseA!.chat == "小张",
          "增量（合成长图）：读出全量导出的末尾")
    if let b = baseA {
        // 上面多了 15 条新消息
        let docB = withNewer(docA, 15, seed: 31, tag: "新")
        let fullB = syntheticRun(docB, dateShift: 15)
        let incB = syntheticRun(docB, dateShift: 15, update: b, outBase: e2eDir + "/小张")
        let gotB = increment(incB)
        check(fullB.ok && fullB.msgs.count == 85 && incB.connected && incB.code == 0 && incB.jsonPath.hasSuffix("_update.json")
              && gotB.count == 15 && gotB.first?.index == 71 && gotB.last?.index == 85 && sameMsgs(gotB, Array(fullB.msgs.suffix(15)))
              && incB.total < 60,
              "增量（合成长图，新增 15 条）：增量文件恰好是新增的 15 条，序号 71～85，内容和全量导出里的这 15 条相同；没有采完整个会话就停了")
        let metaB = readExportFile(path: incB.jsonPath, tailCount: 1)?.meta ?? [:]
        check((metaB["update_of"] as? String) == "小张_20261201.json" && (metaB["first_index"] as? Int) == 71 && (metaB["complete"] as? Bool) == true
              && (metaB["message_count"] as? Int) == 15 && (metaB["gaps"] as? Int) == 0
              && FileManager.default.fileExists(atPath: String(incB.jsonPath.dropLast(5)) + ".csv"),
              "增量（合成长图）：增量文件的元数据")
        // 没有新增
        let incNone = syntheticRun(docA, update: b, outBase: e2eDir + "/小张")
        check(incNone.nothingNew && incNone.connected && incNone.jsonPath.isEmpty, "增量（合成长图）：没有新消息时不写文件")
        // 指错了旧文件：对不上，写成分段文件
        var wrongDoc = synDoc(40, seed: 77)
        for i in wrongDoc.indices { wrongDoc[i].texts = wrongDoc[i].texts.map { (w: $0.w, text: "别的会话" + $0.text) } }
        let wrongRun = syntheticRun(wrongDoc)
        FileManager.default.createFile(atPath: tmpRoot + "/wrong_20261201.json", contents: wrongRun.json)
        var wrongOK = false
        if let wb = loadUpdateBase(path: tmpRoot + "/wrong_20261201.json") {
            let incWrong = syntheticRun(docB, dateShift: 15, update: wb, outBase: e2eDir + "/小张")
            let metaW = readExportFile(path: incWrong.jsonPath, tailCount: 1)?.meta ?? [:]
            wrongOK = !incWrong.connected && incWrong.code == 3 && incWrong.jsonPath.contains("_part-") && (metaW["complete"] as? Bool) == false
                && metaW["update_of"] == nil && incWrong.notes.contains { $0.contains("没能和上次的备份") }
        }
        check(wrongOK, "增量（合成长图）：指错了旧文件时判为没接上，写成分段文件，退出码 3")
        // 没采到上次备份的位置就停了
        let incShort = syntheticRun(docB, stopAfterFrames: 2, dateShift: 15, update: b, outBase: e2eDir + "/小张")
        check(!incShort.connected && incShort.code == 3 && incShort.jsonPath.contains("_part-")
              && incShort.notes.contains { $0.contains("到达上次备份的位置之前就停了") },
              "增量（合成长图）：没采到上次备份的位置就停下时，写成分段文件")
        // 没跑完的增量留下的进度文件：recover 恢复成分段文件
        _ = recovered(incShort.journal, "rec5")
        let rec5 = ((try? FileManager.default.contentsOfDirectory(atPath: tmpRoot + "/rec5")) ?? []).filter { $0.hasSuffix(".json") }
        check(rec5.count == 1 && rec5[0].contains("_part-") && !isUpdateBaseName(rec5[0], chatName: "小张"),
              "增量：recover 没跑完的增量留下的进度文件，得到的是分段文件")
        // 再过一阵又多了 8 条：自动找到上一份增量文件接着往下，序号 86～93
        let docD = withNewer(docB, 8, seed: 33, tag: "再新")
        let nextBase = findUpdateBase(outDir: e2eDir, chatName: "小张")
        var chainOK = false
        if let nb = nextBase {
            let fullD = syntheticRun(docD, dateShift: 23)
            let incD = syntheticRun(docD, dateShift: 23, update: nb, outBase: e2eDir + "/小张")
            let gotD = increment(incD)
            chainOK = nb.fileName == (incB.jsonPath as NSString).lastPathComponent && nb.lastIndex == 85 && nb.tail.count == 40
                && incD.connected && incD.jsonPath.hasSuffix("_update2.json") && gotD.count == 8 && gotD.first?.index == 86 && gotD.last?.index == 93
                && sameMsgs(gotD, Array(fullD.msgs.suffix(8)))
        }
        check(chainOK, "增量（合成长图）：第二次增量自动接在第一次的增量文件后面（分段文件不会被选中），序号 86～93")
    }
    // 接点处正好有一段没采到（一步滚过了头）：增量开头要有缺口标记
    if let b = baseA {
        var gapDoc: [SynMsg]?
        var gapNew = 0
        search: for seed in 50..<120 {
            for k in 4...12 {
                let d = withNewer(docA, k, seed: UInt64(seed), tag: "缺")
                if d[k].top > 610 && d[k].top < 700 {      // 第一屏是 0～583，下一屏从 753 开始：接点落在没采到的那一段里
                    gapDoc = d
                    gapNew = k
                    break search
                }
            }
        }
        var gapOK = false
        try? FileManager.default.createDirectory(atPath: tmpRoot + "/updgap", withIntermediateDirectories: true)
        if let d = gapDoc {
            let inc = syntheticRun(d, jumpAtFrame: 1, dateShift: gapNew, update: b, outBase: tmpRoot + "/updgap/小张")
            let got = increment(inc)
            let meta = readExportFile(path: inc.jsonPath, tailCount: 1)?.meta ?? [:]
            gapOK = inc.connected && inc.code == 0 && got.count >= 2 && got.count <= gapNew && got[0].type == "gap" && got[0].index == 71
                && got.dropFirst().allSatisfy { $0.type != "gap" && $0.date != nil && $0.date! > b.anchor } && (meta["gaps"] as? Int) == 1
                && (meta["first_index"] as? Int) == 71 && inc.notes.contains { $0.contains("没有找到") }
        }
        check(gapOK, "增量（合成长图）：上次备份的最后一条和第一条新增之间有一段没采到时，增量开头有缺口标记，并提示核对")
    }
    // 没采到的那一段落在和上次备份重叠的部分里：不影响增量，也不计入增量文件的缺口数
    if let b = baseA {
        let docG = withNewer(docA, 15, seed: 31, tag: "新")
        var overlapGapOK = false
        for frame in 4...9 where !overlapGapOK {
            let inc = syntheticRun(docG, jumpAtFrame: frame, dateShift: 15, update: b, outBase: tmpRoot + "/updgap/小张")
            let got = increment(inc)
            // 采集过程中确实出现了一处缺口，而且 15 条新增都采到了（缺口在更早的部分）
            guard inc.gaps == 1, inc.connected, got.filter({ $0.type != "gap" }).count == 15 else { continue }
            let meta = readExportFile(path: inc.jsonPath, tailCount: 1)?.meta ?? [:]
            overlapGapOK = inc.code == 0 && got.count == 15 && got.first?.index == 71 && got.last?.index == 85 && (meta["gaps"] as? Int) == 0
            break
        }
        check(overlapGapOK, "增量（合成长图）：缺口落在和上次备份重叠的部分里时，增量照常写出，缺口数为 0")
    }
    // 增量里只有自己在说话：沿用上次备份里自己的昵称
    do {
        var docF = synDoc(60, seed: 41)
        for i in 0..<45 { docF[i].name = "阿青" }
        let fullF = syntheticRun(docF)
        let dir = tmpRoot + "/updme"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/小张_20261201.json", contents: fullF.json)
        var meOK = false
        if let b = loadUpdateBase(path: dir + "/小张_20261201.json") {
            let incF = syntheticRun(withNewer(docF, 5, seed: 42, tag: "新", onlyName: "阿青"), dateShift: 5, update: b, outBase: dir + "/小张")
            let got = increment(incF)
            meOK = b.ownName == "阿青" && incF.connected && got.count == 5 && got.allSatisfy { $0.sender == "me" && $0.senderName == "阿青" }
        }
        check(meOK, "增量（合成长图）：增量里只有自己发言时，sender 仍然是 me（沿用上次备份里自己的昵称）")
    }

    // 9. 采集循环（OcrCaptureLoop）在模拟的「聊天记录」窗口上跑：到头的判定、画面接不上时按文字对位、接着上次的导出往更早采
    struct LoopSim {
        var startOff = 0
        var pages: [Int] = []            // 懒加载：列表先只加载到这些高度（长图坐标，递增），滚到已加载部分的底才加载下一段
        var loadSeconds = 0.0            // 每加载一段要多久
        var queueWhileLoading = true     // 加载期间收到的滚动：攒着、加载完一起生效（true），还是直接丢掉（false）
        var loadOnEvent = false          // 滚到底之后还要再收到一次往下的滚动才开始加载
        var deadAfterBack = false        // 往回滚过一次之后，往更早方向的滚动就不再有反应
        var jumpAtScroll: [Int: Int] = [:]   // 第几次滚动时列表额外多滚多少点（正数往更早）
        var dimFromScroll: Int? = nil    // 从第几次滚动起整幅画面换一套颜色（和之前的截图逐像素对不上，文字不变）
        var interruptAtScroll: Int? = nil
        var killed = false               // 不做收尾（模拟进程被杀：只留下进度文件，没有结束标记）
        var continueBase: ContinueBase? = nil
        var seek = false                 // 接着采之前先定位（seekContinueStart），和真实运行时一样
        var seekGlitch = false           // 定位时看的第一帧里有一条日期被读成了很早
        var animated: [Range<Int>] = []  // 动图：长图里这些像素行每次截图都不一样
        var animFlagged = true           // 截图时这些行有没有被标成「一直在变」
        var goTop = false                // 开始前先回到最新一条（scrollToNewest），和真实运行时一样
        var dateShift = 0
        var ownName: String? = nil
        var idleLimit = 8
    }
    struct LoopResult {
        var complete = false
        var stopReason = ""
        var steps = 0
        var seconds = 0.0                // 模拟时钟一共走了多久
        var endSeconds = 0.0             // 从列表滚到最底到采集结束用了多久
        var textJoins = 0, backSearches = 0, resumed = 0, gaps = 0
        var code: Int32 = -1
        var outcome: ContinueOutcome?
        var notes: [String] = []
        var journal = ""
        var jsonPath = ""
        var msgs: [Message] = []         // 写出的文件里的消息（旧→新）
        var meta: [String: Any] = [:]
        var finalOff = 0
        var scrolls = 0
        var seek: (jumps: Int, backed: Int, found: Bool, stalled: Bool, off: Int)?   // 定位的结果、定位完画面停在哪
        var top: (jumps: Int, off: Int, byDates: Bool)?   // 回到最新一条：滚了几次、停在哪、是不是靠日期兜底停下的
        var rows = 0                     // 进度文件里有多少行
    }
    var loopCount = 0
    func loopRun(_ msgs: [SynMsg], _ sim: LoopSim = LoopSim(), outBase: String? = nil) -> LoopResult {
        loopCount += 1
        var res = LoopResult()
        let stem = outBase ?? (tmpRoot + "/loop\(loopCount)")
        res.journal = stem + (sim.continueBase != nil ? "_continue" : "") + ".progress.jsonl"
        guard let (doc, docH) = synRender(msgs), let (dimDoc, _) = synRender(msgs, dim: true) else { return res }
        let listH = synListH
        var off = min(sim.startOff, max(0, docH - listH))
        var clock = 0.0
        var scrolls = 0
        var pages = sim.pages.filter { $0 < docH }
        var limit = pages.isEmpty ? docH : pages.removeFirst()   // 已经加载到哪里
        var loadingUntil: Double?
        var queued = 0
        var dim = false
        var wentBack = false
        var bottomAt: Double?            // 第一次滚到整个列表最底的时刻
        var frameNo = 0
        var offOf: [ObjectIdentifier: Int] = [:]     // 每张截图是在列表滚到哪里时截的
        func dateLinesOf(_ c: Capture) -> [OCRLine] {
            return synLines(msgs, off: offOf[ObjectIdentifier(c.image)] ?? off, dateShift: sim.dateShift).filter { $0.box.minX >= CGFloat(synW) - kOcrDateWidth }
        }
        func maxOff() -> Int { return max(0, limit - listH) }
        func startLoad() {
            if limit < docH && loadingUntil == nil { loadingUntil = clock + sim.loadSeconds }
        }
        func move(_ d: Int) {
            off = max(0, min(maxOff(), off + d))
            guard off == maxOff() else { return }
            if limit >= docH {
                if bottomAt == nil { bottomAt = clock }
            } else if !sim.loadOnEvent {
                startLoad()
            }
        }
        func tick() {
            guard let u = loadingUntil, clock >= u else { return }
            loadingUntil = nil
            limit = pages.isEmpty ? docH : pages.removeFirst()
            let q = queued
            queued = 0
            if q != 0 { move(q) }
        }
        let screen = ListScreen(
            scroll: { p in
                clock += 0.3
                tick()
                scrolls += 1
                if let k = sim.dimFromScroll, scrolls >= k { dim = true }
                var d = abs(p) >= 100 ? p + (p > 0 ? 50 : -50) : p * 3 / 2
                d += sim.jumpAtScroll[scrolls] ?? 0
                if d < 0 { wentBack = true }
                if sim.deadAfterBack && wentBack && d > 0 { return }
                if loadingUntil != nil {
                    if sim.queueWhileLoading { queued += d }
                    return
                }
                if sim.loadOnEvent && d > 0 && off == maxOff() && limit < docH {
                    startLoad()
                    return
                }
                move(d)
            },
            grab: {
                clock += 0.2
                tick()
                guard let (c, sc) = synFrame(dim ? dimDoc : doc, docH, off) else { return nil }
                offOf[ObjectIdentifier(c.image)] = off
                if sim.animated.isEmpty { return (c, sc) }
                // 动图：这些行的内容每次截图都不一样
                frameNo += 1
                var sig = sc.sig, blank = sc.blank, vol = sc.volatile
                for r in sim.animated {
                    let a = max(0, r.lowerBound - off), b = min(sc.height, r.upperBound - off)
                    if a >= b { continue }
                    for y in a..<b {
                        sig[y] = UInt64(frameNo) &* 0x9E3779B97F4A7C15 &+ UInt64(y)
                        blank[y] = false
                        if sim.animFlagged { vol[y] = true }
                    }
                }
                return (c, FrameScan(height: sc.height, sig: sig, blank: blank, avatar: sc.avatar, volatile: vol))
            },
            blocked: { false },
            pause: { s in
                clock += s
                tick()
            },
            interrupted: { sim.interruptAtScroll.map { scrolls >= $0 } ?? false })
        let col = OcrCollector(scale: 1, width: CGFloat(synW))
        col.recognizer = { _, _ in synLines(msgs, off: off, dateShift: sim.dateShift) }
        guard let writer = JournalWriter(path: res.journal) else { return res }
        let flusher = JournalFlusher(col: col, writer: writer)
        let ownName = sim.ownName ?? sim.continueBase?.ownName
        _ = flusher.writeHeader(journalHeader(chatName: "小张", ownName: ownName, timeZone: cal.timeZone, started: now, width: CGFloat(synW), scale: 1,
                                              listHeight: CGFloat(listH), since: nil, maxMessages: nil,
                                              segment: sim.continueBase != nil, continueOf: sim.continueBase?.fileName))
        move(0)
        guard var (cap, scan) = screen.grab() else { return res }
        if sim.goTop {
            let t = scrollToNewest(cap: cap, scan: scan, screen: screen, fastNewer: { screen.scroll(-2000) }, dateLines: { c, _ in dateLinesOf(c) })
            cap = t.cap
            scan = t.scan
            res.top = (t.jumps, off, t.byDates)
        }
        var glitched = false
        if sim.seek, let b = sim.continueBase {
            let sk = seekContinueStart(anchor: b.anchor, listHeight: listH, cap: cap, scan: scan, screen: screen,
                                       fastOlder: { gentle in screen.scroll(gentle ? 60 : 2000) },
                                       dates: { c, _ in
                                           var ds = dateLinesOf(c).compactMap { parseOcrDate($0.text, calendar: cal) }
                                           if sim.seekGlitch && !glitched {
                                               glitched = true
                                               ds.append(Date(timeIntervalSince1970: 86400 * 365 * 40))
                                           }
                                           return ds.sorted()
                                       })
            cap = sk.cap
            scan = sk.scan
            res.seek = (sk.jumps, sk.backed, sk.found, sk.stalled, off)
        }
        let loop = OcrCaptureLoop(col: col, flusher: flusher, screen: screen, scale: 1, bg: synBg, cap: cap, scan: scan)
        loop.idleLimit = sim.idleLimit
        loop.run()
        res.complete = loop.complete
        res.stopReason = loop.stopReason
        res.steps = loop.steps
        res.seconds = clock
        res.endSeconds = bottomAt.map { clock - $0 } ?? -1
        res.textJoins = loop.textJoins
        res.backSearches = loop.backSearches
        res.resumed = loop.resumed
        res.gaps = col.gapTotal
        res.finalOff = off
        res.scrolls = scrolls
        if sim.killed {
            writer.close()
            return res
        }
        _ = flusher.flush(all: true, dropLast: !loop.complete, steps: loop.steps, oldest: nil, lowMatches: 0)
        flusher.writeEnd(complete: loop.complete, stopReason: loop.stopReason, steps: loop.steps, lowMatches: 0)
        writer.close()
        guard let jf = JournalFile(path: res.journal) else { return res }
        res.rows = jf.rowCount
        var st = quietStats(complete: loop.complete, gaps: col.gapTotal, steps: loop.steps)
        let paths = exportPaths(base: stem, date: now)
        var config = JournalExportConfig(chatName: "小张", ownName: ownName, since: nil, maxMessages: nil, calendar: cal, now: now,
                                         csvPath: paths.csv, jsonPath: paths.json, width: CGFloat(synW))
        func readBack(_ path: String) {
            res.jsonPath = path
            if let info = readExportFile(path: path, tailCount: 1_000_000) {
                res.msgs = info.tail
                res.meta = info.meta
            }
        }
        if let b = sim.continueBase {
            let o = applyContinue(base: b, journal: jf, complete: loop.complete, outBase: stem, config: &config, stats: &st)
            res.outcome = o
            res.notes = st.extra
            if o == .nothingNew || o == .notReached {
                readBack(b.path)
                return res
            }
        }
        res.code = exportFromJournal(jf, stats: st, config: config, onSuccess: {}, onFailure: { "" })
        readBack(config.jsonPath)
        return res
    }
    /// 两组消息除了序号之外都相同。
    func sameContent(_ a: [Message], _ b: [Message]) -> Bool {
        return a.count == b.count && zip(a, b).allSatisfy { x, y in
            var u = x, v = y
            u.index = 0
            v.index = 0
            return csvLine(u, withConf: true) == csvLine(v, withConf: true) && x.date == y.date
        }
    }
    func numbered(_ m: [Message]) -> Bool { return m.enumerated().allSatisfy { $0.element.index == $0.offset + 1 } }

    let loopDoc = synDoc(70, seed: 5)
    let loopDocH = loopDoc.last!.top + loopDoc.last!.height + 30
    // 9.1 没有任何意外：和逐帧理想滚动的结果相同；到头之前来回滚了两轮确认，用时有限
    let lpA = loopRun(loopDoc)
    check(lpA.complete && lpA.stopReason == "已到最早一条" && lpA.code == 0 && lpA.gaps == 0 && sameMsgs(lpA.msgs, synA.msgs)
          && lpA.textJoins == 0 && lpA.resumed == 0,
          "采集循环（模拟窗口）：正常采到头，结果和逐帧理想滚动相同（\(lpA.msgs.count) 条）")
    check(lpA.endSeconds > 6 && lpA.endSeconds < 30 && lpA.finalOff == loopDocH - synListH,
          "采集循环：到头的判定用时有限（滚到底之后 \(Int(lpA.endSeconds)) 秒），结束时画面停在最底")
    // 9.2 懒加载：列表分三段加载，每段要等 4 秒（期间滚动攒着）：不会被当成到头
    let lpB = loopRun(loopDoc, LoopSim(pages: [1500, 3100], loadSeconds: 4))
    check(lpB.complete && lpB.gaps == 0 && sameMsgs(lpB.msgs, synA.msgs),
          "采集循环：消息分批加载、每批等 4 秒时照常采到头，不重不漏")
    // 9.3 加载一批要 25 秒（比连着几步滚不动的等待时间长）：来回滚动确认时发现还有内容，接着采
    let lpC = loopRun(loopDoc, LoopSim(pages: [1500, 3100], loadSeconds: 25))
    check(lpC.complete && lpC.gaps == 0 && sameMsgs(lpC.msgs, synA.msgs) && lpC.resumed >= 1,
          "采集循环：一批消息加载了 25 秒，没有被误判成到头（来回滚动确认后接着采了 \(lpC.resumed) 次），不重不漏")
    // 9.4 同上，但加载期间收到的滚动直接被丢掉
    let lpD = loopRun(loopDoc, LoopSim(pages: [1500, 3100], loadSeconds: 25, queueWhileLoading: false))
    check(lpD.complete && lpD.gaps == 0 && sameMsgs(lpD.msgs, synA.msgs) && lpD.resumed >= 1,
          "采集循环：加载期间的滚动被丢掉时也能接着采，不重不漏")
    // 9.5 滚到底之后要再滚一下才开始加载
    let lpE = loopRun(loopDoc, LoopSim(pages: [1500, 3100], loadSeconds: 3, loadOnEvent: true))
    check(lpE.complete && lpE.gaps == 0 && sameMsgs(lpE.msgs, synA.msgs),
          "采集循环：滚到底后再滚一下才加载下一批的情况，不重不漏")
    // 9.6 一直没反应（加载 10 分钟）：停下，但不算到头；已经采到的写出来，标成不完整
    let lpF = loopRun(loopDoc, LoopSim(pages: [1500], loadSeconds: 600))
    check(!lpF.complete && lpF.stopReason == kNoResponseReason && lpF.code == 3 && (lpF.meta["complete"] as? Bool) == false
          && lpF.msgs.count > 5 && lpF.msgs.count < 40 && sameContent(lpF.msgs, Array(synA.msgs.suffix(lpF.msgs.count))),
          "采集循环：滚动一直没有反应时停下并标成不完整，不说成「已到最早一条」（已采到 \(lpF.msgs.count) 条）")
    // 9.6b 到了底，往回滚有反应，却再也滚不回来：不能当成到头（最后一屏的下半截还没取）
    let lpF2 = loopRun(loopDoc, LoopSim(deadAfterBack: true))
    check(!lpF2.complete && lpF2.stopReason == kNoResponseReason && lpF2.code == 3 && lpF2.msgs.count >= 60
          && sameContent(lpF2.msgs, Array(synA.msgs.suffix(lpF2.msgs.count))),
          "采集循环：往回滚有反应、却滚不回原处时停下并标成不完整")
    // 9.7 一下滚过了头（多滚了一屏半，和上一张截图没有重叠；同时画面重画过，免得合成的色块碰巧对上）：往回滚着按文字找到接点，不记缺口
    let lpG = loopRun(loopDoc, LoopSim(jumpAtScroll: [4: 900], dimFromScroll: 4))
    check(lpG.complete && lpG.gaps == 0 && sameMsgs(lpG.msgs, synA.msgs) && lpG.textJoins >= 1 && lpG.backSearches >= 1,
          "采集循环：一步滚过了一屏半时往回找到接点接上，没有缺口也没有重复")
    // 9.8 整幅画面重画了（逐像素对不上）并且列表往回跳了一段：按文字对位接上，没有缺口也没有重复
    let lpH = loopRun(loopDoc, LoopSim(jumpAtScroll: [5: -560], dimFromScroll: 5))
    check(lpH.complete && lpH.gaps == 0 && sameMsgs(lpH.msgs, synA.msgs) && lpH.textJoins >= 1,
          "采集循环：画面和上一张截图逐像素对不上、列表还往回跳了一段时，按文字对位接上，没有缺口也没有重复")
    // 9.9 按文字对位本身
    do {
        func dl(_ t: String, _ x: CGFloat, _ y: CGFloat) -> DocLine { return DocLine(text: t, x0: x, x1: x + 80, y0: y, y1: y + 14, conf: 1) }
        func fl(_ t: String, _ x: CGFloat, _ y: CGFloat) -> OCRLine { return OCRLine(text: t, box: CGRect(x: x, y: y, width: 80, height: 14), confidence: 1) }
        let recent = (0..<12).map { dl("第\($0)行内容", 68, 1000 + CGFloat($0) * 40) }
        // 这一帧的顶部在长图的 1130 处：第 4 行（1160）在帧里的 30 处
        let frame = (4..<12).map { fl("第\($0)行 内容", 69, 30 + CGFloat($0 - 4) * 40) } + [fl("还没采到的一行", 68, 350)]
        let top = attachFrameByText(recent: recent, frame: frame)
        // 只有两行对得上：不够
        let few = attachFrameByText(recent: recent, frame: Array(frame.prefix(2)))
        // 横向位置对不上的不算
        let wrongX = attachFrameByText(recent: recent, frame: frame.map { fl($0.text, 300, $0.box.minY) })
        // 周期性内容：十几行一模一样，分不出该对到哪一行
        let periodic = attachFrameByText(recent: (0..<12).map { dl("哈哈哈", 68, 1000 + CGFloat($0) * 40) },
                                         frame: (0..<8).map { fl("哈哈哈", 68, 30 + CGFloat($0) * 40) })
        // 版面变过：上面 5 行还在原处，下面 4 行被撑下去了 100 点。接下来要从前沿（最下面）接着取，取下面那组
        let grown = (0..<5).map { fl("第\($0)行内容", 68, 20 + CGFloat($0) * 40) } + (8..<12).map { fl("第\($0)行内容", 68, 20 + CGFloat($0) * 40 + 100) }
        let afterGrow = attachFrameByText(recent: recent, frame: grown)
        // 同一个人连发的等高消息：昵称行每条都一样。只有最上面两条是采过的，下面七条是新的——
        // 新消息的昵称能和采过的昵称「错位对上」七行，比真正对上的六行还多，但它们不独特，分量不够，不能压过真正的位置
        var rec2: [DocLine] = []
        for i in 0..<30 {
            let y = 2000 + CGFloat(i) * 65
            rec2 += [dl("阿青", 68, y + 3), dl("2026年12月9日 10:\(String(format: "%02d", 59 - i))", 411, y + 4), dl("采过的第\(i)句", 68, y + 23)]
        }
        var frame2: [OCRLine] = []
        for j in 0..<9 {
            let y = 10 + CGFloat(j) * 65
            let i = 28 + j        // 帧里第 0、1 条是采过的第 28、29 条
            frame2 += [fl("阿青", 68, y + 3), fl(i < 30 ? "2026年12月9日 10:\(String(format: "%02d", 59 - i))" : "2026年12月9日 09:\(String(format: "%02d", 89 - i))", 411, y + 4),
                       fl(i < 30 ? "采过的第\(i)句" : "新的第\(i)句", 68, y + 23)]
        }
        let alias = attachFrameByText(recent: rec2, frame: frame2)
        // 同一分钟里连着的图片消息：只有昵称和日期，全都一样，间隔也一样——没有可靠的依据，放弃
        var rec3: [DocLine] = [], frame3: [OCRLine] = []
        for i in 0..<8 { rec3 += [dl("阿青", 68, 3000 + CGFloat(i) * 200 + 3), dl("2026年12月9日 10:30", 411, 3000 + CGFloat(i) * 200 + 4)] }
        for j in 0..<3 { frame3 += [fl("阿青", 68, 20 + CGFloat(j) * 200 + 3), fl("2026年12月9日 10:30", 411, 20 + CGFloat(j) * 200 + 4)] }
        let burst = attachFrameByText(recent: rec3, frame: frame3)
        check(top == 1130 && few == nil && wrongX == nil && periodic == nil && afterGrow == 880,
              "按文字对位：算出这一帧在长图里的位置；行数不够、横向位置不对、内容周期性重复时放弃；版面变过时按靠近前沿的那组")
        // 只有三行昵称对得上（间隔不规则，所以只有一个位置说得通）：昵称到处都是，凭这点依据不够
        let ys: [CGFloat] = [0, 70, 190, 300, 480, 560, 700, 790, 930, 1000]
        let namesOnly = attachFrameByText(recent: ys.map { dl("阿青", 68, 4000 + $0) },
                                          frame: [fl("阿青", 68, 10), fl("阿青", 68, 190), fl("阿青", 68, 270)])
        // 两句话交替重复（每句各出现四次）：行数和分量都够，但错开一轮也对得上大半，分不出来
        var rec4: [DocLine] = [], frame4: [OCRLine] = []
        for i in 0..<4 { rec4 += [dl("收到了吗", 68, 5000 + CGFloat(i) * 130), dl("收到了谢谢", 68, 5065 + CGFloat(i) * 130)] }
        for j in 0..<4 { frame4 += [fl("收到了吗", 68, 20 + CGFloat(j) * 130), fl("收到了谢谢", 68, 85 + CGFloat(j) * 130)] }
        let alternating = attachFrameByText(recent: rec4, frame: frame4)
        check(alias == 2000 + 28 * 65 - 10 && burst == nil && namesOnly == nil && alternating == nil,
              "按文字对位：每条都重复的昵称行分量小，不会把位置带偏；只有重复的昵称、日期或交替重复的句子可比时放弃")
    }

    // 9.10 画面里有动图（动画表情、GIF）：它占的像素行每张截图都不一样，判断「列表没动」时不能要求两张截图逐行相同
    do {
        let h = 600
        func frame(_ salt: UInt64, animated: Range<Int> = 0..<0, flagged: Bool = true, shift: Int = 0) -> FrameScan {
            var sig = [UInt64](repeating: 0, count: h), blank = [Bool](repeating: false, count: h), vol = [Bool](repeating: false, count: h)
            for y in 0..<h {
                let d = y + shift
                blank[y] = d % 65 < 20
                sig[y] = blank[y] ? 1 : UInt64(d) &* 0x9E3779B97F4A7C15
                if animated.contains(y) {
                    sig[y] = salt &* 31 &+ UInt64(y)
                    blank[y] = false
                    vol[y] = flagged
                }
            }
            return FrameScan(height: h, sig: sig, blank: blank, avatar: [Bool](repeating: false, count: h), volatile: vol)
        }
        var asked = 0
        func stayed(_ a: FrameScan, _ b: FrameScan, dates: Bool = false) -> Bool {
            return listStayedPut(prev: a, cur: b, sameDates: { asked += 1; return dates })
        }
        let plain = stayed(frame(1), frame(2)) && !stayed(frame(1), frame(2, shift: 130)) && !stayed(frame(1), frame(2, shift: 100_000))
        let anim = stayed(frame(1, animated: 40..<180), frame(2, animated: 40..<180))
            && stayed(frame(1, animated: 40..<180, flagged: false), frame(2, animated: 40..<180, flagged: false))
            && !stayed(frame(1, animated: 40..<180), frame(2, animated: 40..<180, shift: 130))
        let before = asked
        // 整幅画面都在动：像素行比不出来，才去问日期
        let all = stayed(frame(1, animated: 0..<h), frame(2, animated: 0..<h), dates: true) && !stayed(frame(1, animated: 0..<h), frame(2, animated: 0..<h), dates: false)
        check(plain && anim && all && before == 0 && asked == 2,
              "动图：判断列表有没有动时跳过一直在变的像素行（标没标出来都行）；真滚动了不会看成没动；整幅画面都在动时才用日期兜底")
        func dlines(_ ys: [CGFloat], _ t: String = "2026年12月9日 10:30") -> [OCRLine] {
            return ys.map { OCRLine(text: t, box: CGRect(x: 411, y: $0, width: 110, height: 11), confidence: 1) }
        }
        check(sameDateLines(dlines([10, 80, 300]), dlines([300, 11, 79])) && !sameDateLines(dlines([10, 80, 300]), dlines([10, 80, 310]))
              && !sameDateLines(dlines([10, 80]), dlines([10, 80, 300])) && !sameDateLines([], []) && !sameDateLines(dlines([10]), dlines([10], "2026年12月9日 10:31")),
              "动图：日期兜底要求两帧的日期行文字相同、位置相同（差 3 点以内）")
        // 最新一条是动图：回到最新一条时连着两次没动就停，不会一直滚下去；之后照常采到头
        let topAnim = (loopDoc[0].top + 22)..<(loopDoc[0].top + loopDoc[0].height - 2)
        var okTop = false
        var note = ""
        for flagged in [true, false] {
            let r = loopRun(loopDoc, LoopSim(startOff: 2400, animated: [topAnim], animFlagged: flagged, goTop: true))
            guard let t = r.top else { break }
            okTop = t.off == 0 && t.jumps <= 5 && !t.byDates && r.complete && r.stopReason == "已到最早一条" && r.msgs.count == 70 && r.gaps == 0
                && numbered(r.msgs) && sameContent(Array(r.msgs.dropLast()), Array(synA.msgs.dropLast()))
            note = "\(t.jumps)"
            if !okTop { break }
        }
        check(okTop, "动图：最新一条是动图时，回到最新一条滚 \(note) 次就认出到顶了，之后照常采到头（其余 69 条和没有动图时相同）")
        // 大半个画面是没被标出来的动图：像素行和日期兜底都用不上，靠「隔了很多屏日期行还是原样」停下
        let big = loopRun(loopDoc, LoopSim(startOff: 2400, interruptAtScroll: 100_000, animated: [0..<420], animFlagged: false, goTop: true))
        check(big.top != nil && big.top!.off == 0 && big.top!.byDates && big.top!.jumps <= 3 * kToNewestWatch + 2,
              "动图：画面大半都在动、比不出来时，回到最新一条靠日期不再变化停下（滚了 \(big.top?.jumps ?? -1) 次），不会滚满 \(kToNewestLimit) 次")
        // 最早一条是动图：到头的判定照常
        let last = loopDoc[loopDoc.count - 1]
        let endAnim = loopRun(loopDoc, LoopSim(animated: [(last.top + 22)..<(last.top + last.height - 2)]))
        check(endAnim.complete && endAnim.stopReason == "已到最早一条" && endAnim.msgs.count == 70 && endAnim.gaps == 0 && endAnim.endSeconds < 40
              && sameContent(Array(endAnim.msgs.dropFirst()), Array(synA.msgs.dropFirst())),
              "动图：最早一条是动图时照常判定到头（滚到底之后 \(Int(endAnim.endSeconds)) 秒）")
    }

    // 10. 接着上次的导出往更早采（--continue）
    let contDir = tmpRoot + "/cont"
    try? FileManager.default.createDirectory(atPath: contDir, withIntermediateDirectories: true)
    // 10.1 上次采到一半被中断；窗口留在原处，接着采到头：并进同一个文件，和一次采完的结果相同，序号从 1 连续排到底
    let part1 = loopRun(loopDoc, LoopSim(interruptAtScroll: 5), outBase: contDir + "/小张")
    let part1Bytes = (try? Data(contentsOf: URL(fileURLWithPath: part1.jsonPath))) ?? Data()
    check(!part1.complete && part1.code == 3 && part1.msgs.count > 8 && part1.msgs.count < 50 && part1.jsonPath == contDir + "/小张_20261209.json"
          && sameContent(part1.msgs, Array(synA.msgs.suffix(part1.msgs.count))),
          "接着采（准备）：采到一半被中断，写出最新的 \(part1.msgs.count) 条")
    let contBase = loadContinueBase(path: part1.jsonPath)
    check(contBase != nil && contBase!.count == part1.msgs.count && !contBase!.complete && contBase!.head.count == min(40, part1.msgs.count)
          && contBase!.head.first?.index == 1 && contBase!.ownName == "阿青" && continueBaseProblem(contBase!) == nil
          && contBase!.anchor == part1.msgs.compactMap { $0.date }.prefix(5).sorted()[2],
          "接着采：读出上次导出最早的一段")
    if let b = contBase {
        // 窗口停在中断时的位置；脚本先往回滚两屏再开始采
        let cont = loopRun(loopDoc, LoopSim(startOff: max(0, part1.finalOff - 2 * synListH), continueBase: b), outBase: contDir + "/小张")
        let added = synA.msgs.count - part1.msgs.count
        check(cont.outcome == .merged(added: added) && cont.complete && cont.code == 0 && cont.jsonPath == part1.jsonPath
              && sameMsgs(cont.msgs, synA.msgs) && numbered(cont.msgs),
              "接着采：新采到的 \(added) 条并进同一个文件，结果和一次采完的 70 条相同，序号 1～70 连续")
        let csvRows = ((try? String(contentsOfFile: contDir + "/小张_20261209.csv", encoding: .utf8)) ?? "").components(separatedBy: "\r\n").filter { !$0.isEmpty }
        check((cont.meta["complete"] as? Bool) == true && (cont.meta["message_count"] as? Int) == 70 && (cont.meta["gaps"] as? Int) == 0
              && cont.meta["update_of"] == nil && csvRows.count == 71 && csvRows[1].hasPrefix("1,") && csvRows[70].hasPrefix("70,")
              && !FileManager.default.fileExists(atPath: part1.jsonPath + ".tmp")
              && cont.notes.contains { $0.contains("并进同一个文件") },
              "接着采：合并后的元数据（complete、条数）和 CSV 都是整份的")
        // 再来一次：已经到头了，没有更早的消息，文件不动
        let mergedBytes = (try? Data(contentsOf: URL(fileURLWithPath: part1.jsonPath))) ?? Data()
        var againOK = false
        if let b2 = loadContinueBase(path: part1.jsonPath) {
            let again = loopRun(loopDoc, LoopSim(startOff: cont.finalOff, continueBase: b2), outBase: contDir + "/小张")
            againOK = again.outcome == .nothingNew && b2.complete && b2.count == 70
                && ((try? Data(contentsOf: URL(fileURLWithPath: part1.jsonPath))) ?? Data()) == mergedBytes
        }
        check(againOK, "接着采：已经采到头的导出再接着采，没有更早的消息，文件不动")
    }
    // 10.2 分两次接：第一次接着采又被中断（文件变长但仍不完整），第二次才采到头
    do {
        let dir = tmpRoot + "/cont2"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json", contents: part1Bytes)
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json") {
            let mid = loopRun(loopDoc, LoopSim(startOff: max(0, part1.finalOff - 2 * synListH), interruptAtScroll: 6, continueBase: b), outBase: dir + "/小张")
            if case .merged(let n1)? = mid.outcome, n1 > 0, !mid.complete, mid.code == 3, (mid.meta["complete"] as? Bool) == false,
               sameContent(mid.msgs, Array(synA.msgs.suffix(mid.msgs.count))), numbered(mid.msgs), mid.msgs.count == part1.msgs.count + n1,
               let b2 = loadContinueBase(path: dir + "/小张_20261209.json") {
                let fin = loopRun(loopDoc, LoopSim(startOff: max(0, mid.finalOff - 2 * synListH), continueBase: b2), outBase: dir + "/小张")
                ok = fin.complete && sameMsgs(fin.msgs, synA.msgs) && numbered(fin.msgs)
            }
        }
        check(ok, "接着采：中途又被中断时先并进已采到的部分（仍标成不完整），下次再接着采到头，最终和一次采完的相同")
    }
    // 10.3 上次被误判成到头，而且最早的那条消息只采到一半：接着采之后换成完整的版本
    do {
        let dir = tmpRoot + "/cont3"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var kept = Array(synA.msgs.suffix(30))
        for i in kept.indices { kept[i].index = i + 1 }
        let cutAt = kept.firstIndex { $0.type == "text" && $0.content.count >= 8 } ?? 0
        var ok = false
        if cutAt == 0 {
            // 最早的一条是文字：截掉后半（上次停下时它只露出了上面一截）
        }
        var base3 = Array(kept[cutAt...])
        for i in base3.indices { base3[i].index = i + 1 }
        let fullFirst = base3[0]
        base3[0].content = String(fullFirst.content.prefix(max(2, fullFirst.content.count / 2)))
        let st = quietStats(complete: true, gaps: 0)
        let meta = exportMeta(chatName: "小张", now: now, calendar: cal, stats: st, count: base3.count)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json", contents: Data(renderJSON(base3, meta: meta).utf8))
        if let b = loadContinueBase(path: dir + "/小张_20261209.json"), b.complete {
            // 这 base3.count 条对应长图里最上面的 base3.count 条消息；窗口停在它们的下边界附近
            let stopY = loopDoc[base3.count - 1].top
            let run = loopRun(loopDoc, LoopSim(startOff: max(0, stopY - 2 * synListH), continueBase: b), outBase: dir + "/小张")
            ok = run.complete && sameMsgs(run.msgs, synA.msgs) && numbered(run.msgs) && run.notes.contains { $0.contains("完整版本") }
        }
        check(ok, "接着采：上次被误判成到头、最早一条只采到一半时，接着采到真正的最早一条，那一条换成完整的版本")
    }
    // 10.4 窗口的位置离上次停下的地方太远（已经在更早的地方了）：接不上，写成分段文件，上次的文件不动
    do {
        let dir = tmpRoot + "/cont4"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json", contents: part1Bytes)
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json") {
            let far = loopRun(loopDoc, LoopSim(startOff: part1.finalOff + 3 * synListH, continueBase: b), outBase: dir + "/小张")
            ok = far.outcome == .notConnected && far.code == 3 && far.jsonPath.contains("_part-") && (far.meta["complete"] as? Bool) == false
                && ((try? Data(contentsOf: URL(fileURLWithPath: dir + "/小张_20261209.json"))) ?? Data()) == part1Bytes
                && far.notes.contains { $0.contains("没能和上次的导出") } && !isContinueBaseName((far.jsonPath as NSString).lastPathComponent, chatName: "小张")
        }
        check(ok, "接着采：窗口的位置和上次导出的内容没有重叠时判为没接上，写成分段文件，上次的文件不动")
    }
    // 10.5 窗口停在比上次停下的位置更靠上（更新）的地方：多采到的那一段不会重复写进去
    do {
        let dir = tmpRoot + "/cont5"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json", contents: part1Bytes)
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json") {
            let top = loopRun(loopDoc, LoopSim(startOff: 0, continueBase: b), outBase: dir + "/小张")
            ok = top.complete && sameMsgs(top.msgs, synA.msgs) && numbered(top.msgs)
        }
        check(ok, "接着采：窗口停在更靠上的位置（甚至最新一条）时，已经导出过的部分不会重复")
    }
    // 10.6 接着采的进程被杀：recover 把进度文件里的消息并进它接着的那份导出
    do {
        let dir = tmpRoot + "/cont6"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json", contents: part1Bytes)
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json") {
            let dead = loopRun(loopDoc, LoopSim(startOff: max(0, part1.finalOff - 2 * synListH), interruptAtScroll: 7, killed: true, continueBase: b),
                               outBase: dir + "/小张")
            let code = runRecover(Args(["x", "recover", dead.journal, "--quiet"]))
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }
            let got = readExportFile(path: dir + "/小张_20261209.json", tailCount: 1_000_000)
            if let g = got {
                ok = code == 3 && files == ["小张_20261209.json"] && g.tail.count > part1.msgs.count && numbered(g.tail)
                    && sameContent(g.tail, Array(synA.msgs.suffix(g.tail.count))) && (g.meta["complete"] as? Bool) == false
                    && FileManager.default.fileExists(atPath: dead.journal)
            }
        }
        check(ok, "接着采：进程被杀后用 recover，进度文件里的消息并进它接着的那份导出（仍标成不完整），进度文件保留")
    }
    // 10.7 读导出文件：逐行读和整份解析一致；原样重新写出时逐字节相同
    do {
        let dir = tmpRoot + "/cont7"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/小张_20261209.json"
        FileManager.default.createFile(atPath: path, contents: synA.json)
        var viaLines: [Message] = []
        let reader = ExportFileReader(path: path)
        try? reader?.forEach { m in
            viaLines.append(m)
            return true
        }
        // 被别的工具重新排过版（不再是一条消息一行）
        var viaWhole: [Message] = []
        if let obj = try? JSONSerialization.jsonObject(with: synA.json), let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) {
            FileManager.default.createFile(atPath: dir + "/pretty.json", contents: pretty)
            try? ExportFileReader(path: dir + "/pretty.json")?.forEach { m in
                viaWhole.append(m)
                return true
            }
        }
        // 一份空的进度文件 + 把这份导出原样接在后面：写出来的两个文件应当和原来的逐字节相同
        let emptyJournal = dir + "/empty.progress.jsonl"
        FileManager.default.createFile(atPath: emptyJournal, contents: Data((journalHeader(chatName: "小张", ownName: "阿青", timeZone: cal.timeZone, started: now,
                                                                                         width: CGFloat(synW), scale: 1, listHeight: CGFloat(synListH),
                                                                                         since: nil, maxMessages: nil) + "\n").utf8))
        var same = false
        if let jf = JournalFile(path: emptyJournal), let r = reader {
            var config = JournalExportConfig(chatName: "小张", ownName: "阿青", since: nil, maxMessages: nil, calendar: cal, now: now,
                                             csvPath: dir + "/again.csv", jsonPath: dir + "/again.json", width: CGFloat(synW))
            config.appendBase = r
            config.countWrittenGaps = true
            let code = exportFromJournal(jf, stats: quietStats(complete: true, gaps: 0), config: config, onSuccess: {}, onFailure: { "" })
            same = code == 0 && (try? Data(contentsOf: URL(fileURLWithPath: dir + "/again.json"))) == synA.json
                && (try? Data(contentsOf: URL(fileURLWithPath: dir + "/again.csv"))) == synA.csv
        }
        check(viaLines.count == 70 && sameMsgs(viaLines, synA.msgs) && sameMsgs(viaWhole, synA.msgs) && same,
              "接着采：导出文件逐行读、整份解析的结果一致；原样重新写出时 CSV / JSON 逐字节相同")
    }
    // 10.7b 上次的导出里有缺口标记：合并后缺口标记还在原处（序号顺延），缺口数是两部分之和
    do {
        let dir = tmpRoot + "/cont7b"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var withGap = part1.msgs
        withGap.insert(gapMarkerMessage(), at: 5)
        for i in withGap.indices { withGap[i].index = i + 1 }
        var st = quietStats(complete: false, gaps: 1)
        st.gaps = 1
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json",
                                       contents: Data(renderJSON(withGap, meta: exportMeta(chatName: "小张", now: now, calendar: cal, stats: st, count: withGap.count)).utf8))
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json"), b.gaps == 1, b.count == withGap.count {
            let run = loopRun(loopDoc, LoopSim(startOff: max(0, part1.finalOff - 2 * synListH), continueBase: b), outBase: dir + "/小张")
            let added = 70 - part1.msgs.count
            ok = run.complete && run.msgs.count == 71 && numbered(run.msgs) && run.msgs[added + 5].type == "gap"
                && sameContent(run.msgs.filter { $0.type != "gap" }, synA.msgs) && (run.meta["gaps"] as? Int) == 1 && (run.meta["message_count"] as? Int) == 71
        }
        check(ok, "接着采：上次的导出里的缺口标记合并后还在原处，缺口数不丢")
    }
    // 10.7c 上次的导出其实已经采全了，只是没来得及确认到头（标成不完整）：接着采确认之后，只把它改成完整
    do {
        let dir = tmpRoot + "/cont7c"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let st = quietStats(complete: false, gaps: 0)
        FileManager.default.createFile(atPath: dir + "/小张_20261209.json",
                                       contents: Data(renderJSON(synA.msgs, meta: exportMeta(chatName: "小张", now: now, calendar: cal, stats: st, count: 70)).utf8))
        var ok = false
        if let b = loadContinueBase(path: dir + "/小张_20261209.json"), !b.complete {
            let run = loopRun(loopDoc, LoopSim(startOff: loopDocH, continueBase: b), outBase: dir + "/小张")
            ok = run.outcome == .merged(added: 0) && run.complete && run.code == 0 && (run.meta["complete"] as? Bool) == true
                && sameMsgs(run.msgs, synA.msgs) && run.jsonPath == dir + "/小张_20261209.json"
        }
        check(ok, "接着采：上次已经采全、只是标成不完整时，确认到头后把它改成完整，消息不变")
    }
    // 10.7d 开始采之前的定位（seekContinueStart）：窗口留在上次停下的位置、或者停在比那更早的地方
    do {
        let dir = tmpRoot + "/cont7d"
        var ok = false
        var note = ""
        for (k, start) in [part1.finalOff, loopDocH].enumerated() {
            let d = dir + "/\(k)"
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: d + "/小张_20261209.json", contents: part1Bytes)
            guard let b = loadContinueBase(path: d + "/小张_20261209.json") else { break }
            let run = loopRun(loopDoc, LoopSim(startOff: start, continueBase: b, seek: true), outBase: d + "/小张")
            guard let sk = run.seek else { break }
            ok = run.complete && sameMsgs(run.msgs, synA.msgs) && numbered(run.msgs) && sk.jumps == 0 && sk.found && !sk.stalled
                && sk.backed >= 2 && sk.off < part1.finalOff - synListH && sk.off > part1.finalOff - 4 * synListH
            note += (k == 0 ? "" : "、") + "\(sk.backed)"
            if !ok { break }
        }
        check(ok, "接着采的定位：窗口留在上次停下的位置、或停在更早的地方时，往回退到和上次导出重叠一屏多的位置再开始（退了 \(note) 屏），结果和一次采完的相同")
    }
    // 10.7e 窗口关掉重开过，回到了最新一条：先快速滚到上次停下的位置（不采集），已经导出过的部分只重采接缝附近的一小段
    do {
        let dir = tmpRoot + "/cont7e"
        try? FileManager.default.createDirectory(atPath: dir + "/full", withIntermediateDirectories: true)
        let long = synDoc(200, seed: 11)
        let longH = long.last!.top + long.last!.height + 30
        let full = loopRun(long, outBase: dir + "/full/小张")
        let partL = loopRun(long, LoopSim(interruptAtScroll: 24), outBase: dir + "/小张")
        let partBytes = (try? Data(contentsOf: URL(fileURLWithPath: partL.jsonPath))) ?? Data()
        let todo = 200 - partL.msgs.count
        check(full.complete && full.msgs.count == 200 && numbered(full.msgs) && !partL.complete && partL.msgs.count > 60 && partL.msgs.count < 170
              && partL.finalOff > 6 * synListH,
              "接着采的定位（准备）：200 条的长列表，上次采了最新的 \(partL.msgs.count) 条就被中断")
        func fresh(_ name: String) -> ContinueBase? {
            let d = dir + "/" + name
            try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: d + "/小张_20261209.json", contents: partBytes)
            return loadContinueBase(path: d + "/小张_20261209.json")
        }
        var ok = false
        var note = ""
        if let b = fresh("a") {
            let run = loopRun(long, LoopSim(startOff: 0, continueBase: b, seek: true), outBase: dir + "/a/小张")
            if let sk = run.seek {
                ok = run.complete && run.outcome == .merged(added: todo) && sameMsgs(run.msgs, full.msgs) && numbered(run.msgs)
                    && sk.jumps >= 3 && sk.found && !sk.stalled && sk.off > partL.finalOff - 4 * synListH && sk.off < partL.finalOff - synListH
                    && run.rows < todo + 40
                note = "快速滚了 \(sk.jumps) 次、往回退 \(sk.backed) 屏，重采了 \(run.rows - todo) 条已经导出过的"
            }
        }
        check(ok, "接着采的定位：窗口回到最新一条时先快速滚到上次停下的位置（\(note)），合并结果和一次采完的 200 条相同")
        // 快速滚的途中微信分批加载（每批等 4 秒，期间的滚动攒着）：等得到，不会滚过头接不上
        var lazyOK = false
        if let b = fresh("b") {
            let run = loopRun(long, LoopSim(startOff: 0, pages: [2500, 5000, 7500, 10000, 12500], loadSeconds: 4, continueBase: b, seek: true), outBase: dir + "/b/小张")
            if let sk = run.seek {
                lazyOK = run.complete && run.outcome == .merged(added: todo) && sameMsgs(run.msgs, full.msgs) && numbered(run.msgs)
                    && sk.found && !sk.stalled && run.rows < todo + 40
            }
        }
        check(lazyOK, "接着采的定位：快速滚的途中列表分批加载（每批 4 秒）也能滚到位，合并结果相同")
        // 定位时第一帧里有一条日期被读成了很早：不会以为已经到了上次停下的位置
        var glitchOK = false
        if let b = fresh("g") {
            let run = loopRun(long, LoopSim(startOff: 0, continueBase: b, seek: true, seekGlitch: true), outBase: dir + "/g/小张")
            if let sk = run.seek {
                glitchOK = run.complete && sameMsgs(run.msgs, full.msgs) && numbered(run.msgs) && sk.jumps >= 3 && run.rows < todo + 40
            }
        }
        check(glitchOK, "接着采的定位：画面里一条日期识别错成很早时不会提前停下")
        // 快速滚的途中卡住不动了（一批消息怎么也加载不出来）：采到的都是上次已经有的，不写分段文件，上次的文件不动，标成没采完
        var stuckOK = false
        if let b = fresh("c") {
            let run = loopRun(long, LoopSim(startOff: 0, pages: [2500], loadSeconds: 100_000, continueBase: b, seek: true), outBase: dir + "/c/小张")
            if let sk = run.seek {
                let left = (try? FileManager.default.contentsOfDirectory(atPath: dir + "/c")) ?? []
                stuckOK = sk.stalled && !run.complete && run.outcome == .notReached && run.stopReason == kNoResponseReason
                    && ((try? Data(contentsOf: URL(fileURLWithPath: dir + "/c/小张_20261209.json"))) ?? Data()) == partBytes
                    && !left.contains { $0.contains("_part-") } && run.notes.contains { $0.contains("还没采到上次导出") }
            }
        }
        check(stuckOK, "接着采的定位：途中一直滚不动时不算到头；采到的都是上次已经导出过的，不写分段文件，上次的文件不动")
        // 卡住的地方画面里正好有动图：照样认得出「没动」，不会把每次截图不同当成还在滚
        var stuckAnim = false
        if let b = fresh("d") {
            let run = loopRun(long, LoopSim(startOff: 0, pages: [2500], loadSeconds: 100_000, continueBase: b, seek: true, animated: [2100..<2230]), outBase: dir + "/d/小张")
            if let sk = run.seek { stuckAnim = sk.stalled && sk.jumps <= 3 && !run.complete && run.outcome == .notReached && run.scrolls < 200 }
        }
        check(stuckAnim, "接着采的定位：卡住的地方画面里有动图时照样认得出没动")
        _ = longH
    }
    // 10.8 选哪一份接着采、参数检查
    do {
        let dir = tmpRoot + "/cont8"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func put(_ name: String, exportedAt: Date, extraMeta: [(String, String)] = [], source: String = kOcrSourceLabel) {
            var st = quietStats(complete: false, gaps: 0)
            st.sourceLabel = source
            st.metaExtra = extraMeta
            let msgs = Array(synA.msgs.suffix(12)).enumerated().map { i, m -> Message in
                var x = m
                x.index = i + 1
                return x
            }
            FileManager.default.createFile(atPath: dir + "/" + name,
                                           contents: Data(renderJSON(msgs, meta: exportMeta(chatName: "小张", now: exportedAt, calendar: cal, stats: st, count: msgs.count)).utf8))
        }
        put("小张_20261201.json", exportedAt: now.addingTimeInterval(-8 * 86400))
        put("小张_20261207.json", exportedAt: now.addingTimeInterval(-2 * 86400))
        put("小张_recovered_20261205.json", exportedAt: now.addingTimeInterval(-4 * 86400))
        put("小张_20261208_update.json", exportedAt: now.addingTimeInterval(-86400), extraMeta: [("update_of", jsonString("小张_20261207.json")), ("first_index", "13")])
        put("小张_part-101500_20261209.json", exportedAt: now)
        put("小张三_20261209.json", exportedAt: now)
        put("direct_20261209.json", exportedAt: now, source: "WeChat for Mac chat-history window")
        let picked = findContinueBase(outDir: dir, chatName: "小张")
        func failed(_ a: [String], _ chat: String = "小张") -> Bool {
            if case .failed = resolveContinueBase(Args(["x", "export"] + a), outDir: dir, chatName: chat) { return true }
            return false
        }
        func based(_ a: [String], _ chat: String = "小张") -> String? {
            if case .base(let b) = resolveContinueBase(Args(["x", "export"] + a), outDir: dir, chatName: chat) { return b.fileName }
            return nil
        }
        check(picked?.fileName == "小张_20261207.json" && isContinueBaseName("小张_20261207.json", chatName: "小张")
              && !isContinueBaseName("小张_20261208_update.json", chatName: "小张") && !isContinueBaseName("小张_part-101500_20261209.json", chatName: "小张")
              && !isContinueBaseName("小张三_20261209.json", chatName: "小张") && isContinueBaseName("小张_recovered2_20261205.json", chatName: "小张"),
              "接着采：自动选这个会话最近一次写出的全量导出；增量文件、分段文件、别的会话不选")
        check(based(["--continue"]) == "小张_20261207.json" && based(["--continue-from", dir + "/小张_part-101500_20261209.json"]) == "小张_part-101500_20261209.json"
              && failed(["--continue-from", dir + "/小张_20261208_update.json"]) && failed(["--continue-from", dir + "/direct_20261209.json"])
              && failed(["--continue-from", dir + "/没有.json"]) && failed(["--continue"], "chat") && failed(["--continue"], "别人")
              && failed(["--continue", "--update"]) && failed(["--continue", "--since", "2026-12-01"]) && failed(["--continue", "--max-messages", "5"])
              && failed(["--continue", "--from-current"]) && failed(["--continue", "--source", "main"]) && failed(["--continue", "x.json"])
              && exportArgsProblem(Args(["x", "export", "--continue", "--update"])) != nil && exportArgsProblem(Args(["x", "export", "--continue"])) == nil
              && wantsContinue(Args(["x", "export", "--continue-from", "a.json"])) && !wantsContinue(Args(["x", "export"])),
              "接着采：--continue / --continue-from 的参数检查（增量文件、直接读界面的导出不能接；和别的选项的冲突）")
        // 很长的进度文件（窗口当时停在很靠上的位置）：对齐用的那一段要跳过前面几百条已经导出过的，落在上次导出最早那一段附近
        do {
            var text = journalHeader(chatName: "小张", ownName: nil, timeZone: cal.timeZone, started: now, width: CGFloat(synW), scale: 1,
                                     listHeight: CGFloat(synListH), since: nil, maxMessages: nil, segment: true, continueOf: "x.json") + "\n"
            for i in 0..<900 {
                var row = OcrRow(top: CGFloat(i) * 65, bottom: CGFloat(i + 1) * 65)
                row.dateLine = DocLine(text: dateText(i), x0: 411, x1: 521, y0: CGFloat(i) * 65 + 4, y1: CGFloat(i) * 65 + 15, conf: 1)
                if i == 100 { row.dateLine?.text = dateText(5000) }      // 一条日期识别错成很早
                row.lines = [DocLine(text: "第\(i)条", x0: 68, x1: 200, y0: CGFloat(i) * 65 + 23, y1: CGFloat(i) * 65 + 37, conf: 1)]
                text += journalRow(row, n: i + 1) + "\n"
            }
            let jp = dir + "/long_continue.progress.jsonl"
            FileManager.default.createFile(atPath: jp, contents: Data(text.utf8))
            // 上次导出最早的 40 条对应第 700～739 行（旧→新即 739…700）
            let head = (700..<740).reversed().enumerated().map { k, i -> Message in
                let d = cal.date(byAdding: .minute, value: -i * 7, to: now)!
                return Message(index: k + 1, time: isoString(d, cal), timeSource: "exact", sender: "other", senderName: "小张", type: "text", content: "第\(i)条", date: d)
            }
            var winOK = false
            if let jf = JournalFile(path: jp), let any = loadContinueBase(path: dir + "/小张_20261207.json") {
                var b = any
                b.head = head
                b.anchor = head.compactMap { $0.date }.prefix(5).sorted()[2]
                let win = journalJoinWindow(jf, base: b, width: CGFloat(synW), calendar: cal)
                let ar = alignWithPrevious(old: b.head.reversed(), new: win.msgs)
                winOK = (win.rows.first ?? -1) >= 680 && (win.rows.first ?? 999) <= 700 && (win.rows.last ?? 0) >= 755 && win.msgs.count < 120
                    && ar.connected && ar.matched == 40 && win.rows[ar.cut - 1] == 739
            }
            check(winOK, "接着采：进度文件很长时，对齐用的那一段落在上次导出最早一段附近（一条日期识别错不影响），接点找在第 739 行")
            // 「采到的全是上次已经有的」只在每一条都比上次导出最早那一段新的时候成立（容许个别日期识别错）；
            // 只采到一两条、但它们比上次导出更早时不算——那是新内容，要留下
            func shortJournal(_ name: String, _ idx: [Int]) -> JournalFile? {
                var t = journalHeader(chatName: "小张", ownName: nil, timeZone: cal.timeZone, started: now, width: CGFloat(synW), scale: 1,
                                      listHeight: CGFloat(synListH), since: nil, maxMessages: nil, segment: true, continueOf: "x.json") + "\n"
                for (k, i) in idx.enumerated() {
                    var row = OcrRow(top: CGFloat(k) * 65, bottom: CGFloat(k + 1) * 65)
                    row.dateLine = DocLine(text: dateText(i), x0: 411, x1: 521, y0: CGFloat(k) * 65 + 4, y1: CGFloat(k) * 65 + 15, conf: 1)
                    row.lines = [DocLine(text: "第\(i)条", x0: 68, x1: 200, y0: CGFloat(k) * 65 + 23, y1: CGFloat(k) * 65 + 37, conf: 1)]
                    t += journalRow(row, n: k + 1) + "\n"
                }
                let jp = dir + "/" + name + "_continue.progress.jsonl"
                FileManager.default.createFile(atPath: jp, contents: Data(t.utf8))
                return JournalFile(path: jp)
            }
            var reachOK = false
            if let any = loadContinueBase(path: dir + "/小张_20261207.json"),
               let newer2 = shortJournal("n2", [300, 301]), let older2 = shortJournal("o2", [900, 901]),
               let newerMany = shortJournal("nm", Array(300..<330) + [5000]), let mixed = shortJournal("mx", [300, 900, 301, 901, 302, 303, 304, 305]) {
                var b = any
                b.head = head
                b.anchor = head.compactMap { $0.date }.prefix(5).sorted()[2]
                func win(_ j: JournalFile) -> (reached: Bool, allNewer: Bool) {
                    let w = journalJoinWindow(j, base: b, width: CGFloat(synW), calendar: cal)
                    return (w.reached, w.allNewer)
                }
                reachOK = win(newer2) == (false, true) && win(older2) == (false, false) && win(newerMany) == (false, true) && win(mixed) == (false, false)
                var st = quietStats(complete: false, gaps: 0)
                var cfg = JournalExportConfig(chatName: "小张", ownName: nil, since: nil, maxMessages: nil, calendar: cal, now: now,
                                              csvPath: dir + "/x.csv", jsonPath: dir + "/x.json", width: CGFloat(synW))
                reachOK = reachOK && applyContinue(base: b, journal: newer2, complete: false, outBase: dir + "/小张", config: &cfg, stats: &st) == .notReached
                    && applyContinue(base: b, journal: older2, complete: false, outBase: dir + "/小张", config: &cfg, stats: &st) == .notConnected
                    && cfg.jsonPath.contains("_part-")
            }
            check(reachOK, "接着采：只有采到的每一条都比上次导出最早一段新（容许个别日期识别错）才算「还没采到上次停下的位置」；采到的是更早的内容时仍写成分段文件")
        }
        func msg(_ t: String, _ type: String = "text", minutes: Double = 0) -> Message {
            let d = now.addingTimeInterval(minutes * 60)
            return Message(index: 1, time: isoString(d, cal), timeSource: "exact", sender: "other", senderName: "小张", type: type, content: t, date: d)
        }
        check(isFullerVersion(old: msg("今天下午三点"), new: msg("今天下午三点在老地方见，别迟到")) && isFullerVersion(old: msg("[图片]", "image"), new: msg("[图片]", "image"))
              && !isFullerVersion(old: msg("今天下午三点"), new: msg("今天下午三点在老地方见", minutes: 5)) && !isFullerVersion(old: msg("好"), new: msg("好的"))
              && !isFullerVersion(old: msg("今天下午三点"), new: msg("明天下午三点在老地方见")) && !isFullerVersion(old: msg("一样的话"), new: msg("一样的话")),
              "接着采：判断「这次采到的是上次那条的完整版本」只认同一分钟、以上次的内容开头的更长文字，或同为图片类")
    }

    // 8. 进度文件写不进去（用进程的文件大小上限模拟磁盘满）：文件截回上一批末尾，这一批留到下次重试，
    //    连续三次失败才要求停止；恢复之后补写，最终文件和从没失败过的逐字节相同
    do {
        func feed(_ col: OcrCollector, _ range: Range<Int>) {
            for i in range {
                let top = CGFloat(12 + 65 * i)
                col.avatars.append(DocAvatar(y0: top, y1: top + 34, sig: i % 2 == 0 ? sigA : sigB))
                col.lines.append(dl(i % 2 == 0 ? "阿青" : "小张", 68, 100, top + 3, h: 13))
                col.lines.append(dl(dateText(i), 411, 532, top + 4, conf: 0.5, h: 12))
                col.lines.append(dl("正文\(i)", 68, 200, top + 23))
            }
            col.committedPx = 12 + 65 * range.upperBound
        }
        func fileSize(_ path: String) -> Int {
            return ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.intValue ?? -1
        }
        /// 分七批喂入，每批之后写一次。fail 为 true 时，第 0、4 批写完后把文件大小上限压到刚好不够写下一批，
        /// 第 3、6 批之后放开：于是第 1～3 批、第 5～6 批写不进去，第 4 批和最后一次补写成功。
        func run(_ path: String, fail: Bool) -> (results: [Bool], sizes: [Int], rows: Int) {
            let col = OcrCollector(scale: 1, width: 560)
            col.frameHeightPt = 583
            guard let writer = JournalWriter(path: path) else { return ([], [], 0) }
            let flusher = JournalFlusher(col: col, writer: writer)
            _ = flusher.writeHeader(journalHeader(chatName: "小张", ownName: nil, timeZone: cal.timeZone, started: now, width: 560, scale: 1,
                                                  listHeight: 583, since: nil, maxMessages: nil))
            var results: [Bool] = [], sizes: [Int] = []
            var saved = rlimit()
            getrlimit(RLIMIT_FSIZE, &saved)
            if fail { signal(SIGXFSZ, SIG_IGN) }
            for b in 0..<7 {
                feed(col, (b * 12)..<(b * 12 + 12))
                results.append(flusher.flush(all: false, steps: b, oldest: nil, lowMatches: 0))
                sizes.append(fileSize(path))
                if fail && (b == 0 || b == 4) {
                    var low = saved
                    low.rlim_cur = rlim_t(sizes[b] + 100)
                    setrlimit(RLIMIT_FSIZE, &low)
                }
                if fail && (b == 3 || b == 6) { setrlimit(RLIMIT_FSIZE, &saved) }
            }
            if fail { signal(SIGXFSZ, SIG_DFL) }
            results.append(flusher.flush(all: true, steps: 7, oldest: nil, lowMatches: 0))
            flusher.writeEnd(complete: true, stopReason: "自测", steps: 7, lowMatches: 0)
            writer.close()
            return (results, sizes, flusher.rowsWritten)
        }
        let good = run(tmpRoot + "/good.progress.jsonl", fail: false)
        let full = run(tmpRoot + "/full.progress.jsonl", fail: true)
        let goodData = try? Data(contentsOf: URL(fileURLWithPath: tmpRoot + "/good.progress.jsonl"))
        let fullData = try? Data(contentsOf: URL(fileURLWithPath: tmpRoot + "/full.progress.jsonl"))
        let jf = JournalFile(path: tmpRoot + "/full.progress.jsonl")
        check(good.results == [Bool](repeating: true, count: 8) && good.sizes[1] > good.sizes[0] && good.rows == 84
              && full.results == [true, true, true, false, true, true, true, true] && full.sizes.count == 7 && full.sizes[0] == good.sizes[0]
              && full.sizes[1...3].allSatisfy { $0 == full.sizes[0] } && full.sizes[4] == good.sizes[4]
              && full.sizes[5...6].allSatisfy { $0 == full.sizes[4] }
              && goodData != nil && goodData == fullData && jf?.rowCount == 84 && jf?.badLines == 0 && jf?.end != nil,
              "进度文件：写不进去时截回上一批末尾、留到下次重试，连续三次失败才要求停止（成功一次后重新计数）；补写后的文件和没失败过的逐字节相同")
    }

    try? FileManager.default.removeItem(atPath: tmpRoot)

    print(failures == 0 ? "✓ 自测通过：\(checks) 项全部正确" : "✗ 自测失败：\(failures)/\(checks) 项不正确")
    return failures == 0 ? 0 : 1
}

// MARK: - 入口

setlinebuf(stdout)   // 输出被重定向到文件或管道时也逐行写出，进度提示不会积在缓冲区里
let gArgs = Args(CommandLine.arguments)
switch gArgs.cmd {
case "selftest":
    exit(runSelftest())
case "probe":
    exit(runProbe(gArgs))
case "export":
    exit(runExport(gArgs))
case "recover":
    exit(runRecover(gArgs))
default:
    print("""
    用法：
      swift wechat_ui_export.swift selftest              逻辑自测（不需要微信）
      swift wechat_ui_export.swift probe [--show-text]   探测微信窗口的界面结构
      swift wechat_ui_export.swift export [--name 名称] [--max-messages N] [--since yyyy-MM-dd] [--out 目录]
      swift wechat_ui_export.swift export --update       增量备份：只导出上次备份之后的消息
      swift wechat_ui_export.swift export --continue     上次没采到最早一条就停了：接着它往更早采，并进同一个文件
      swift wechat_ui_export.swift recover <进度文件>     把截图识别模式留下的进度文件转成 CSV / JSON
    详细选项见文件开头的注释。
    """)
    exit(gArgs.cmd == "help" ? 0 : 64)
}
