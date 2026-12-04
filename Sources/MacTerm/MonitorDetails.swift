import SwiftUI

struct ServerSummary {
    var disk = "—", users = "—", uptime = "—"

    var diskBar = "—", diskTable = ""
    private struct Mount {
        let device: String, total: UInt64, used: UInt64, available: UInt64, percent: String, path: String
        var columns: [String] { [device, humanKiB(total), humanKiB(used), humanKiB(available), percent, path] }
    }

    init(_ output: String = "") {
        var mounts = [Mount](), omitted = 0
        for line in output.split(separator: "\n") {
            if line.hasPrefix("mount\t") {
                let f = line.split(separator: "\t")
                if f.count == 7, let total = UInt64(f[2]), let used = UInt64(f[3]), let avail = UInt64(f[4]) {
                    mounts.append(Mount(device: String(f[1]), total: total, used: used, available: avail,
                                        percent: String(f[5]), path: String(f[6])))
                }
                continue
            }
            let fields = line.split(separator: " ")
            switch fields.first {
            case "disk" where fields.count == 3:
                if let used = UInt64(fields[1]), let total = UInt64(fields[2]), total > 0, used <= total {
                    disk = "\(humanKiB(used)) / \(humanKiB(total))"
                }
            case "omitted" where fields.count == 2: omitted = Int(fields[1]) ?? 0
            case "users":
                users = fields.count == 1 ? "无登录记录" : fields.dropFirst().joined(separator: "、")
            case "uptime" where fields.count == 2:
                if let seconds = UInt64(fields[1]) {
                    let days = seconds / 86400, hours = seconds / 3600 % 24
                    if days >= 7 { uptime = "\(days) 天" }
                    else if days > 0 { uptime = "\(days) 天 \(hours) 小时" }
                    else if seconds >= 3600 { uptime = "\(hours) 小时" }
                    else if seconds < 360 { uptime = "<0.1 小时" }
                    else { uptime = String(format: "%.1f 小时", Double(seconds) / 3600) }
                }
            default: break
            }
        }
        guard !mounts.isEmpty else { return }
        diskBar = mounts.prefix(3).map { "\($0.path) \($0.percent)" }.joined(separator: " · ")
        let rows = [["文件系统", "容量", "已用", "可用", "使用率", "挂载点"]] + mounts.map(\.columns)
        func width(_ field: String) -> Int { field.reduce(0) { $0 + ($1.isASCII ? 1 : 2) } }
        let widths = (0..<5).map { i in rows.map { width($0[i]) }.max() ?? 0 }
        diskTable = rows.map { row in
            (0..<5).map { row[$0] + String(repeating: " ", count: widths[$0] - width(row[$0]) + 2) }.joined() + row[5]
        }.joined(separator: "\n")
        if omitted > 0 { diskTable += "\n另有 \(omitted) 个挂载点" }
    }
}

struct DetailFields: OptionSet {
    let rawValue: Int
    static let disk = Self(rawValue: 1), users = Self(rawValue: 2), uptime = Self(rawValue: 4)
    static let all: Self = [.disk, .users, .uptime]
    var command: String {
        var parts = [String]()
        if contains(.disk) { parts.append(#"""
        df -klPT | awk 'NR>1 && $2!="tmpfs" && $2!="devtmpfs" && $2!="squashfs" && ($1 ~ /^\/dev\// || $2=="zfs" || $7=="/") && !seen[$1]++ {
            used+=$4; total+=$3; n++; path=$7; for(i=8;i<=NF;i++) path=path " " $i
            row=sprintf("mount\t%s\t%s\t%s\t%s\t%s\t%s",substr($1,1,128),$3,$4,$5,$6,substr(path,1,256))
            rank=(path=="/" ? 1e30 : $3+0)
            for(i=1;i<=3;i++) if(!top[i] || rank>size[i]) {
                for(j=3;j>i;j--) {top[j]=top[j-1]; size[j]=size[j-1]; best[j]=best[j-1]}
                top[i]=n; size[i]=rank; best[i]=row; break
            }
            if(n<=24) rows[n]=row
        } END {
            if(total>0) printf "disk %.0f %.0f\n",used,total
            for(i=1;i<=3;i++) if(top[i]) {print best[i]; shown[top[i]]=1; count++}
            for(i=1;i<=n && i<=24;i++) if(!shown[i]) {print rows[i]; count++}
            if(n>count) print "omitted",n-count
        }'
        """#) }
        if contains(.users) { parts.append("""
        if logins=$(who); then printf '%s\\n' "$logins" | awk 'BEGIN{printf "users"} NF {if(!n[$1]++) names[++i]=$1} END{for(j=1;j<=i;j++) printf " %s(×%d)",names[j],n[names[j]]; print ""}'; fi
        """) }
        if contains(.uptime) { parts.append("""
        awk '{printf "uptime %.0f\\n",int($1)}' /proc/uptime
        """) }
        return (parts + [":"]).joined(separator: "\n")
    }
}

extension Remote {
    func monitorDetails(_ fields: DetailFields) throws -> ServerSummary {
        return ServerSummary(try output(fields.command, limit: 32768))
    }
}

struct MonitorDetails: View {
    @ObservedObject var session: Session
    let summary: ServerSummary, error: String, loading: Bool
    let refresh: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("服务器详情").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                icon("arrow.clockwise", "刷新") { refresh() }.disabled(loading)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                row("CPU", session.cpuLabel)
                row("内存 · 已用 / 总量", session.memory)
                row("硬盘 · 已用 / 总量", summary.disk)
                row("登录用户", summary.users)
                row("运行时间", summary.uptime)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
        }.sidebarHintOverlay().padding(12).frame(width: 330, alignment: .leading)
    }
    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(verbatim: value).monospacedDigit().textSelection(.enabled)
        }
    }
}
