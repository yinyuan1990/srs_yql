//
//  SrtDirectEngine.swift
//  srs
//
//  SRT直推媒体引擎（对应 Android SrtDirectEngine.kt）：
//  相机原始帧（FrameThrottler 推送节流后、滤镜前）→ VideoToolbox H.264 → SEI 打时间戳 → TS → SRT → MediaMTX。
//
//  - 采集/预览/镜头/曝光仍由 WebRTCManager + CustomAVCaptureVideoCapturer 负责，本引擎只管编码与传输；
//  - 编码尺寸 = 档位参数宽高（采集比它小时按采集尺寸等比缩，不放大）；尺寸/帧率/GOP/QP上限/峰值变化 →
//    下一帧换新编码器（SRT 不断）；只改码率 → 运行中 setBitrate；
//  - 延迟/限速变化 → 主动重连（流名不变）；
//  - tick() 每秒由 WebRTCManager 调用：统计行（进 SRT 日志）+ 峰值控制。
//

import Foundation
import CoreVideo

extension Notification.Name {
    /// WebSocketManager → WebRTCManager：srt_params / srt_exposure / srt_cam_query 原始 config 字典（userInfo）
    static let srtDirectCommand = Notification.Name("SrtDirectCommand")
    /// WebSocketManager → ContentView：总后台 / PC 下发推流方式（userInfo["mode"] = "srt" / "srs"）
    static let publishModeSwitch = Notification.Name("PublishModeSwitch")
}

/// 总后台「用户管理」/ PC 相机设定下发推流方式（CONFIG_UPDATE ptype=publish_mode）：
/// 推流页退回登录页，登录页按新方式自动登录一次（一次性；以后手动登录按哪个按钮走哪种）
enum PublishModeSwitch {
    /// 登录页读到非空就按它自动登录一次（"srt" = 立即登入 / "srs" = 老版本登录），用完清空
    static var pendingMode: String?
    /// 本次运行最近一次登录成功的账号密码：没勾「记住密码」时自动重登用（只在内存，不落盘）
    static var lastUsername = ""
    static var lastPassword = ""

    static var currentMode: String { UserDefaults.standard.string(forKey: "publish_mode") == "srs" ? "srs" : "srt" }

    static func normalize(_ raw: Any?) -> String? {
        switch (raw as? String)?.lowercased() {
        case "srs": return "srs"
        case "srt": return "srt"
        default: return nil
        }
    }

    static func modeName(_ mode: String) -> String { mode == "srs" ? "省流模式(SRS)" : "SRT" }
}

protocol SrtDirectEngineHost: AnyObject {
    /// 连接线程调用：生成本次连接的地址/延迟/streamid（可阻塞取 token）；nil=本次不连
    func srtTarget(attempt: Int, plan: SrtDirectParams.Plan) -> SdSrtSender.Target?
    /// 某次连接的首个关键帧已发出（编码回调线程）
    func onSrtLive(attempt: Int)
    func onSrtLost(reason: String)
}

final class SrtDirectEngine {
    /// 期望的视频参数（WebRTCManager 按档位/清晰度/推送帧率算好给进来）
    struct VideoReq: Equatable {
        let plan: SrtDirectParams.Plan
        let fps: Int
        /// 目标码率（档位码率 × 清晰度%），峰值控制器在此基础上再乘系数
        let kbps: Int
    }

    /// 每秒快照（上报 CONFIG_STATE / UI 用）
    struct Snapshot {
        let connected: Bool
        let live: Bool
        let encKbps: Int
        let encFps: Int
        let capFps: Int
        let rttMs: Int
        let lossRate: Double
        let line: String
    }

    weak var host: SrtDirectEngineHost?

    private let lock = NSLock()
    private var req: VideoReq?
    private var encoder: SdH264Encoder?
    private var failedConfig: SdH264Encoder.Config?
    /// 编码器失效重建的节流（后台时系统可能一直不给建会话，别每帧重建）
    private var lastBrokenRebuildMs: Int64 = 0
    /// 峰值控制要的 QP 上限（≠ 档位值时）。VideoToolbox 运行中改 MaxAllowedFrameQP 不生效
    /// （s88888888 10-31：抬到 45 后 1080p 仍 35~41Mbps），只能按新值重建编码器
    private var qpBoost: Int?
    private var sender: SdSrtSender?
    private let muxLock = NSLock()
    private let muxer = SdTsMuxer()
    private let peak = SdPeakController()
    private let fpsGuard = SdFpsGuard()
    private weak var statEncoder: SdH264Encoder?
    private var lastFramesIn: Int64 = 0
    private var lastFramesDropped: Int64 = 0
    private var capFrames: Int64 = 0
    private(set) var encodeWidth = 0
    private(set) var encodeHeight = 0
    private(set) var inputWidth = 0
    private(set) var inputHeight = 0

    private final class EncoderBox { weak var encoder: SdH264Encoder? }

    // MARK: - 视频参数

    /// 档位/清晰度/帧率/srtParams 变化（结构性变化留到下一帧换编码器）
    func setVideo(_ r: VideoReq, reason: String) {
        lock.lock()
        let old = req
        req = r
        failedConfig = nil
        if old?.plan != r.plan, qpBoost != nil {
            // 新参数：峰值控制从头来；编码器下一帧按档位 QP 重建（走「只改 QP」那条，不再重置）
            qpBoost = nil
            peak.reset(r.plan, qpRuntime: Self.peakQpRuntime(encoder))
            fpsGuard.reset(r.plan)
        }
        let enc = encoder
        let s = sender
        var bitrateMsg: String?
        if let enc, old != r, let size = targetSizeLocked(r), !Self.structuralChange(enc.config, config(for: r, size: size)) {
            if let old, old.plan != r.plan {
                if peak.curPMax != r.plan.qpPMax { enc.setQpMax(r.plan.qpPMax) }
                peak.reset(r.plan, qpRuntime: Self.peakQpRuntime(enc))
                fpsGuard.reset(r.plan)
            }
            let target = r.kbps * peak.ratePct / 100
            enc.setBitrate(target)
            bitrateMsg = "改码率 → \(target)kbps（\(reason)，档位码率×清晰度=\(r.kbps)，峰值控制\(peak.ratePct)%）"
        }
        lock.unlock()
        if let bitrateMsg { SdLog.i(bitrateMsg) }
        // 延迟/限速只在连接时生效 → 变了就主动重连（流名不变）
        if let s, let tgt = s.currentTarget, tgt.latencyMs != r.plan.latencyMs || tgt.maxBwKbps != r.plan.maxBwKbps {
            s.reconnect("延迟 \(tgt.latencyMs)→\(r.plan.latencyMs)ms / 限速 \(tgt.maxBwKbps)→\(r.plan.maxBwKbps)kbps")
        }
    }

    var currentReq: VideoReq? {
        lock.lock(); defer { lock.unlock() }
        return req
    }

    // MARK: - 帧输入（相机线程）

    func appendFrame(_ pixelBuffer: CVPixelBuffer, hostPtsNs: Int64) {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        lock.lock()
        capFrames += 1
        inputWidth = w
        inputHeight = h
        guard let r = req, let size = targetSizeLocked(r) else { lock.unlock(); return }
        var want = config(for: r, size: size)
        var enc = encoder
        var rebuildMsg: String?
        var retired: SdH264Encoder?
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let brokenRebuild = (enc?.broken ?? false) && nowMs - lastBrokenRebuildMs >= 2000
        // 只有 QP 上限变（峰值控制抬 / 回落）→ 重建但保留峰值控制状态；其它结构变化 / 失效重建 → 峰值控制从头来，QP 回档位值
        var qpOnly = false
        if enc == nil || brokenRebuild || Self.structuralChange(enc!.config, want, ignoreQp: true) {
            if qpBoost != nil { qpBoost = nil; want = config(for: r, size: size) }
        } else if enc!.config.qpPMax != want.qpPMax {
            qpOnly = true
        }
        let needNew = enc == nil || Self.structuralChange(enc!.config, want)
        if (needNew && want != failedConfig) || brokenRebuild {
            let old = enc
            if brokenRebuild { lastBrokenRebuildMs = nowMs }
            do {
                let created = try makeEncoder(want)
                encoder = created
                encodeWidth = want.width
                encodeHeight = want.height
                if qpOnly {
                    let target = r.kbps * peak.ratePct / 100
                    created.setBitrate(target)
                } else {
                    peak.reset(r.plan, qpRuntime: Self.peakQpRuntime(created))
                    fpsGuard.reset(r.plan)
                }
                enc = created
                let from = old.map { "\($0.config.width)x\($0.config.height)@\($0.config.fps)" } ?? "无"
                if qpOnly, let old {
                    rebuildMsg = "峰值控制 QP上限 \(old.config.qpPMax)→\(want.qpPMax) 重建编码器生效" +
                        "（运行中改不生效）目标\(r.kbps * peak.ratePct / 100)kbps（SRT 不断，下一帧出关键帧）"
                } else if brokenRebuild, let old {
                    rebuildMsg = "🔁 编码器失效（VideoToolbox 错误 \(old.lastErrorStatus)，连续 \(old.consecutiveErrors) 帧失败）→ 重建" +
                        " \(want.width)x\(want.height)@\(want.fps) 目标\(want.bitrateKbps)kbps（SRT 不断，下一帧出关键帧）"
                } else {
                    rebuildMsg = "换编码器 \(from) → \(want.width)x\(want.height)@\(want.fps) 目标\(want.bitrateKbps)kbps" +
                        " GOP\(want.gopSec)s 采集\(w)x\(h)（SRT 不断）"
                }
                retired = old
            } catch {
                if !brokenRebuild { failedConfig = want }
                if qpOnly { qpBoost = nil }
                rebuildMsg = brokenRebuild
                    ? "⚠️ 编码器失效后重建失败: \(error.localizedDescription)，2 秒后再试"
                    : "⚠️ 编码器创建失败 \(want.width)x\(want.height)@\(want.fps) QP上限\(want.qpPMax): \(error.localizedDescription)，保持原编码器"
            }
        }
        lock.unlock()
        // 旧会话在锁外失效：VideoToolbox 回调可能正等 lock（onEncoded），锁内 Invalidate 会互等
        retired?.stop()
        if let rebuildMsg { SdLog.i(rebuildMsg) }
        enc?.encode(pixelBuffer, hostPtsNs: hostPtsNs)
    }

    func requestKeyFrame() {
        lock.lock(); let enc = encoder; lock.unlock()
        enc?.requestKeyFrame()
    }

    /// 编码尺寸：档位宽高；采集比它小时按采集等比缩（不放大），偶数对齐
    private func targetSizeLocked(_ r: VideoReq) -> (width: Int, height: Int)? {
        let pw = r.plan.width, ph = r.plan.height
        guard inputWidth > 0, inputHeight > 0 else { return nil }
        if inputWidth >= pw && inputHeight >= ph { return (pw & ~1, ph & ~1) }
        let scale = min(Double(inputWidth) / Double(pw), Double(inputHeight) / Double(ph))
        let w = max(2, Int(Double(pw) * scale) & ~1)
        let h = max(2, Int(Double(ph) * scale) & ~1)
        return (w, h)
    }

    private func config(for r: VideoReq, size: (width: Int, height: Int)) -> SdH264Encoder.Config {
        SdH264Encoder.Config(width: size.width, height: size.height, fps: r.fps, bitrateKbps: r.kbps,
                             bitrateMode: r.plan.bitrateMode, qpPMax: qpBoost ?? r.plan.qpPMax, qpMin: r.plan.iosQpMin,
                             gopSec: r.plan.gopSec, peakKbps: r.plan.peakKbps,
                             vbrCeilingKbps: r.plan.peakKbps > 0
                                ? min(r.plan.peakKbps, r.plan.peakKbps * r.kbps / max(1, r.plan.bitrateKbps)) : 0,
                             lowLatencyWanted: r.plan.iosLowLatency)
    }

    /// 低延迟码控下 QP 上限归保帧控制器管，峰值控制只降码率（上行不够时）
    private static func peakQpRuntime(_ enc: SdH264Encoder?) -> Bool {
        guard let enc else { return false }
        return enc.qpConfigured && !enc.lowLatency
    }

    private static func structuralChange(_ a: SdH264Encoder.Config, _ b: SdH264Encoder.Config,
                                         ignoreQp: Bool = false) -> Bool {
        a.width != b.width || a.height != b.height || a.fps != b.fps || a.gopSec != b.gopSec ||
        a.bitrateMode != b.bitrateMode || (!ignoreQp && a.qpPMax != b.qpPMax) || a.qpMin != b.qpMin ||
        a.peakKbps != b.peakKbps
    }

    private func makeEncoder(_ cfg: SdH264Encoder.Config) throws -> SdH264Encoder {
        let box = EncoderBox()
        let enc = try SdH264Encoder(config: cfg) { [weak self] data, ptsUs, isKey, hostPtsNs in
            guard let self, let me = box.encoder else { return }
            self.onEncoded(from: me, data: data, ptsUs: ptsUs, isKey: isKey, hostPtsNs: hostPtsNs)
        }
        box.encoder = enc
        return enc
    }

    private func onEncoded(from enc: SdH264Encoder, data: [UInt8], ptsUs: Int64, isKey: Bool, hostPtsNs: Int64) {
        lock.lock()
        let current = encoder === enc
        let s = sender
        lock.unlock()
        // 换编码器时新旧短暂并存：只收当前编码器的输出（muxer 非线程安全）
        guard current, let s, s.connected else { return }
        // 每帧打上 采集/编码完成 墙钟时间（SEI），PC 据此算端到端延迟
        let nowWall = Int64(Date().timeIntervalSince1970 * 1000)
        let cap = SdLatencySei.captureWallMs(hostPtsNs: hostPtsNs, nowWallMs: nowWall)
        let stamped = SdLatencySei.insert(data, captureMs: cap > 0 ? cap : nowWall, encodedMs: nowWall)
        muxLock.lock()
        let ts = muxer.mux(stamped, ptsUs: ptsUs, isKey: isKey)
        muxLock.unlock()
        s.offer(ts, isKey: isKey)
    }

    // MARK: - SRT

    func startSender() {
        lock.lock()
        guard sender == nil else { lock.unlock(); return }
        let s = SdSrtSender(
            targetProvider: { [weak self] attempt in
                guard let self, let r = self.currentReq else { return nil }
                return self.host?.srtTarget(attempt: attempt, plan: r.plan)
            },
            onNeedKeyFrame: { [weak self] in self?.requestKeyFrame() },
            onLive: { [weak self] attempt in self?.host?.onSrtLive(attempt: attempt) },
            onLost: { [weak self] reason in self?.host?.onSrtLost(reason: reason) })
        sender = s
        resetStatBaselinesLocked()
        lock.unlock()
        s.start()
    }

    func stopSender() {
        lock.lock()
        let s = sender
        sender = nil
        lock.unlock()
        s?.stop()
    }

    var senderConnected: Bool {
        lock.lock(); let s = sender; lock.unlock()
        return s?.connected ?? false
    }

    var senderLive: Bool {
        lock.lock(); let s = sender; lock.unlock()
        return s?.live ?? false
    }

    /// 停推流 + 释放编码器（采集由 WebRTCManager 管）
    func stop() {
        stopSender()
        lock.lock()
        let enc = encoder
        encoder = nil
        qpBoost = nil
        encodeWidth = 0
        encodeHeight = 0
        lock.unlock()
        enc?.stop()
    }

    // MARK: - PC「SRT设置」回读（编码/链路部分；相机部分由 WebRTCManager 补）

    func encoderState() -> [String: Any] {
        lock.lock()
        let r = req
        let enc = encoder
        let s = sender
        var m: [String: Any] = [
            "width": encodeWidth,
            "height": encodeHeight,
            "fps": r?.fps ?? 0,
            "kbps": r?.kbps ?? 0,
        ]
        if let r {
            m["profile"] = r.plan.profile
            m["qpIMin"] = r.plan.qpIMin
            m["qpIMax"] = r.plan.qpIMax
            m["qpPMin"] = r.plan.qpPMin
            m["qpPMax"] = r.plan.qpPMax
            m["qpOk"] = enc?.qpConfigured ?? false
            m["qpAvg"] = -1
            m["qpPMaxNow"] = peak.curPMax
        }
        lock.unlock()
        m["latencyMs"] = s?.currentTarget?.latencyMs ?? (r?.plan.latencyMs ?? 0)
        if let s {
            m["rttMs"] = Int(s.rttMs)
            m["sndBufMs"] = s.sndBufMs
            m["srtState"] = s.state
        }
        return m
    }

    // MARK: - 每秒统计

    private var lastTickMs: Int64 = 0
    private var lastCapFrames: Int64 = 0
    private var lastEncFrames: Int64 = 0
    private var lastSent: Int64 = 0
    private var lastLoss: Int64 = 0
    private var lastRetrans: Int64 = 0
    private var lastDrop: Int64 = 0

    private func resetStatBaselinesLocked() {
        lastSent = 0; lastLoss = 0; lastRetrans = 0; lastDrop = 0
    }

    func tick(extra: String? = nil) -> Snapshot {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        lock.lock()
        let dt = lastTickMs == 0 ? 1.0 : Double(max(1, now - lastTickMs)) / 1000.0
        lastTickMs = now
        let enc = encoder
        let s = sender
        let r = req
        let capNow = capFrames
        let capFps = capNow >= lastCapFrames ? Int(Double(capNow - lastCapFrames) / dt) : 0
        lastCapFrames = capNow
        let encFrames = enc?.framesTotal ?? 0
        let encAlive = enc != nil && encFrames != lastEncFrames
        lastEncFrames = encFrames
        let encKbps = encAlive ? (enc?.statKbps ?? 0) : 0
        let encFps = encAlive ? (enc?.statFps ?? 0) : 0

        // SRT 累计值在新 socket 上会归零 → 回退时重置基线
        func delta(_ cur: Int64, _ last: Int64) -> Int64 { cur >= last ? cur - last : cur }
        let sent = s?.sentTotal ?? 0
        let loss = s?.lossTotal ?? 0
        let retrans = s?.retransTotal ?? 0
        let drop = s?.sndDropTotal ?? 0
        let dSent = delta(sent, lastSent)
        let dLoss = delta(loss, lastLoss)
        let dRetrans = delta(retrans, lastRetrans)
        let dDrop = delta(drop, lastDrop)
        lastSent = sent; lastLoss = loss; lastRetrans = retrans; lastDrop = drop
        let lossRate = dSent > 0 ? min(1.0, max(0.0, Double(dLoss) / Double(dSent))) : 0.0

        // 峰值控制器
        var peakMsg: String?
        if let enc, let r, let s {
            let connected = s.connected
            if let res = peak.tick(encKbps: encKbps, sndBufMs: s.sndBufMs, rttMs: Int(s.rttMs), connected: connected) {
                switch res.step {
                case .qp(let from, let to)?:
                    qpBoost = to == r.plan.qpPMax ? nil : to
                    peakMsg = "\(res.raised ? "压峰值" : "回落") QP上限 \(from)→\(to)（\(res.reason)）→ 下一帧重建编码器"
                case .rate(let fromPct, let toPct)?:
                    let target = r.kbps * toPct / 100
                    enc.setBitrate(target)
                    peakMsg = "\(res.raised ? "压峰值" : "回落") 目标码率 \(fromPct)%→\(toPct)%=\(target)kbps（\(res.reason)）"
                case nil:
                    peakMsg = "峰值超标但无可再降：\(res.reason)"
                }
            }
        }
        // 保帧控制器（低延迟码控）：按这一秒「出帧 / 进帧」调 QP 上限
        var guardMsg: String?
        var inN = 0, dropN = 0
        if let enc {
            if statEncoder !== enc {
                statEncoder = enc
                lastFramesIn = enc.framesIn
                lastFramesDropped = enc.framesDropped
            }
            inN = Int(max(0, enc.framesIn - lastFramesIn))
            dropN = Int(max(0, enc.framesDropped - lastFramesDropped))
            lastFramesIn = enc.framesIn
            lastFramesDropped = enc.framesDropped
            if enc.lowLatency, let r, s?.connected == true,
               let g = fpsGuard.tick(inFrames: inN, outFrames: max(0, inN - dropN), encKbps: encKbps,
                                     targetKbps: enc.curAvgKbps > 0 ? enc.curAvgKbps : r.kbps * peak.ratePct / 100,
                                     curQp: qpBoost ?? r.plan.qpPMax) {
                qpBoost = g.to == r.plan.qpPMax ? nil : g.to
                guardMsg = "QP上限 \(g.from)→\(g.to)（\(g.reason)）→ 下一帧重建编码器"
            }
        }
        let peakDesc = peak.levelDesc
        let targetKbps = (r?.kbps ?? 0) * peak.ratePct / 100
        let ew = encodeWidth, eh = encodeHeight, iw = inputWidth, ih = inputHeight
        lock.unlock()
        if let peakMsg { SdLog.i("峰值控制 \(peakMsg)") }
        if let guardMsg { SdLog.i("保帧 \(guardMsg)") }

        var line = "统计 \(s?.state ?? "未推流")"
        line += " | 采集\(capFps)fps(\(iw)x\(ih))"
        let qpMinNow = enc?.curQpMin ?? 0
        let avgKbps = enc?.curAvgKbps ?? 0
        line += " | 编码 \(ew)x\(eh) \(encKbps)kbps/目标\(targetKbps)\(avgKbps > targetKbps ? "(VBR均值\(avgKbps))" : "") \(encFps)fps QP上限\(enc?.curQpMax ?? 0)"
        if qpMinNow > 0 { line += " 下限\(qpMinNow)" }
        if enc?.lowLatency == true { line += " 低延迟码控 丢帧\(dropN)/\(inN)" }
        line += " I\((enc?.lastIBytes ?? 0) / 1024)KB P均\((enc?.statPAvgBytes ?? 0) / 1024)KB P峰\((enc?.statPMaxBytes ?? 0) / 1024)KB"
        if let enc, enc.encodeErrors > 0 { line += " 编码错误\(enc.encodeErrors)" }
        if let s {
            line += " | SRT 发送\(String(format: "%.2f", s.sendMbps))Mbps 估计\(String(format: "%.1f", s.bandwidthMbps))Mbps RTT\(Int(s.rttMs))ms"
            line += " 发送缓冲\(s.sndBufMs)ms 在途\(s.flightPkts) 本秒丢\(dLoss) 重传\(dRetrans) 迟到丢\(dDrop) 断线丢帧\(s.droppedFrames) 重连\(s.reconnects)"
        }
        line += " | 峰值控制 \(peakDesc)"
        if let extra, !extra.isEmpty { line += " | \(extra)" }
        SdLog.i(line)
        return Snapshot(
            connected: s?.connected ?? false,
            live: s?.live ?? false,
            encKbps: encKbps,
            encFps: encFps,
            capFps: capFps,
            rttMs: Int(s?.rttMs ?? 0),
            lossRate: lossRate,
            line: line)
    }
}

/// 峰值控制器（照 Android SdPeakController.kt）：每秒看编码实际 kbps 与 SRT 发送缓冲。
/// - 超标：实际码率 > peakKbps，或发送缓冲 > 45% latency，连续 holdSec 秒 →
///   先 QP 上限 += qpStep（≤ qpCeil，iOS 15+ MaxAllowedFrameQP）；QP 到顶或不支持 → 目标码率降 10%/档（最多到 50%）。
/// - 拥塞保护：上面两样到底后发送缓冲仍持续超标（上行真不够）→ QP 上限一步放到 jamQp，码率再降到最低 jamRateMin%。
///   上行被视频挤满时 WebSocket 心跳/指令也过不去（PC 显示码率 0、调不了参数），拥塞久了 SRT 也会断。
/// - 平稳：实际码率 ≤ 80% 峰值且发送缓冲 < 15% latency，连续 recoverSec 秒 → 撤销最近一步。
/// - 11-12：上面说的「发送缓冲」先扣掉 RTT 基线再比（peakCtrl.rttComp，缺省开）。libsrt 的 msSndBuf 是「还没被对端
///   确认的数据时长」，上行再空也有 0.7~0.9 个 RTT，和码率无关；原来直接拿它和 latency 比，延迟 120ms 的档位
///   （超低网 / 高清 / 超高帧）门槛是 54 / 18ms，RTT 过 55~60ms 的手机开推十几秒就被压到 20% 且永远回不来
///   （hyn112233：RTT 65~73ms，目标 2200 实际 430；近 3 天 RTT ≥55ms 的 iOS 账号 29 个里 25 个一半以上时间被压）。
///   基线 = 本次连接见过的最小 RTT（断线重学）：真拥塞时 RTT 自己也会涨到几秒，用当前 RTT 会把拥塞一起扣掉。
final class SdPeakController {
    static let jamQp = 45
    static let jamRateMin = 20

    enum Step {
        case qp(from: Int, to: Int)
        case rate(fromPct: Int, toPct: Int)
    }

    struct Result {
        let step: Step?
        let raised: Bool
        let reason: String
    }

    private var plan: SrtDirectParams.Plan?
    private var qpRuntime = false
    private var steps: [Step] = []
    private var overSec = 0
    private var calmSec = 0
    /// RTT 基线 = 本次连接见过的最小 RTT（ms，0 = 还没读到）；断线清零，换编码器 / 换参数不清（网络没变）
    private var rttBase = 0

    /// 当前 QP 上限（含控制器抬高量）
    private(set) var curPMax = 0
    /// 当前码率系数（百分比）
    private(set) var ratePct = 100

    var levelDesc: String {
        steps.isEmpty ? "平稳" : "已介入\(steps.count)步(QP≤\(curPMax) 码率\(ratePct)%)"
    }

    /// 新编码器/新参数：清零
    func reset(_ p: SrtDirectParams.Plan, qpRuntime: Bool) {
        plan = p
        self.qpRuntime = qpRuntime
        steps.removeAll()
        overSec = 0
        calmSec = 0
        curPMax = p.qpPMax
        ratePct = 100
    }

    func tick(encKbps: Int, sndBufMs: Int, rttMs: Int, connected: Bool) -> Result? {
        guard let p = plan else { return nil }
        // RTT 基线：只取最小值（拥塞时 RTT 会涨，不能跟着涨）；断线后下一条连接重新学
        if !connected {
            rttBase = 0
        } else if rttMs > 0 {
            rttBase = rttBase == 0 ? rttMs : min(rttBase, rttMs)
        }
        if !p.peakEnable || !connected {
            overSec = 0; calmSec = 0
            return nil
        }
        // 发送缓冲里天生就有约一个 RTT 的「已发出、等确认」的数据，扣掉基线后才是真正堆住的（基线不超过 latency）
        let base = p.peakRttComp ? min(rttBase, p.latencyMs) : 0
        let bufExcess = max(0, sndBufMs - base)
        let calmPct = min(p.peakBufCalmPct, p.peakBufOverPct)
        // 低延迟码控（qpRuntime=false）由编码器自己守码率，VBR 均值又放开到峰值附近：
        //   再拿「实际 > 峰值」判超标会贴着峰值来回压，只按发送缓冲（上行不够）判
        let peakOver = qpRuntime && p.peakKbps > 0 && encKbps > p.peakKbps
        let bufOver = bufExcess > p.latencyMs * p.peakBufOverPct / 100
        let calm = (!qpRuntime || p.peakKbps <= 0 || encKbps <= p.peakKbps * 8 / 10) && bufExcess < p.latencyMs * calmPct / 100
        let bufDesc = "发送缓冲\(sndBufMs)ms" + (base > 0 ? "(扣RTT基线\(base)ms后\(bufExcess)ms)" : "")
        if peakOver || bufOver {
            overSec += 1; calmSec = 0
        } else if calm {
            calmSec += 1; overSec = 0
        } else {
            overSec = 0; calmSec = 0
        }
        var why = ""
        if peakOver { why += "实际\(encKbps)kbps>峰值\(p.peakKbps)" }
        if bufOver { why += (why.isEmpty ? "" : " ") + bufDesc + ">\(p.peakBufOverPct)%延迟" }
        if overSec >= p.holdSec {
            overSec = 0
            let jamQp = max(Self.jamQp, p.qpCeil)
            let s: Step?
            var jam = false
            if qpRuntime && curPMax < p.qpCeil {
                s = .qp(from: curPMax, to: min(p.qpCeil, curPMax + p.qpStep))
            } else if ratePct > 50 {
                s = .rate(fromPct: ratePct, toPct: ratePct - 10)
            } else if bufOver && qpRuntime && curPMax < jamQp {
                s = .qp(from: curPMax, to: jamQp); jam = true
            } else if bufOver && ratePct > Self.jamRateMin {
                s = .rate(fromPct: ratePct, toPct: ratePct - 10); jam = true
            } else {
                s = nil
            }
            guard let step = s else {
                let floor = bufOver ? "QP 上限 \(jamQp) 且码率 \(Self.jamRateMin)%" : "QP 上限 \(p.qpCeil) 且码率 50%"
                return Result(step: nil, raised: true, reason: "\(why)（已到 \(floor)，无可再降）")
            }
            apply(step)
            steps.append(step)
            return Result(step: step, raised: true, reason: "\(why) 连续\(p.holdSec)s" + (jam ? "，上行不够 → 拥塞保护" : ""))
        }
        if calmSec >= p.recoverSec, let last = steps.popLast() {
            calmSec = 0
            let back: Step
            switch last {
            case .qp(let from, let to): back = .qp(from: to, to: from)
            case .rate(let fromPct, let toPct): back = .rate(fromPct: toPct, toPct: fromPct)
            }
            apply(back)
            return Result(step: back, raised: false, reason: "平稳\(p.recoverSec)s（实际\(encKbps)kbps \(bufDesc)）")
        }
        return nil
    }

    private func apply(_ s: Step) {
        switch s {
        case .qp(_, let to): curPMax = to
        case .rate(_, let toPct): ratePct = toPct
        }
    }
}

/// 保帧控制器（只在 iOS 低延迟码控下用）：低延迟码控守码率，QP 到上限还超预算就丢帧；
/// 这里每秒看「出帧 / 进帧」，丢太多就抬 QP 上限，画面简单了再一点点降回档位值。
///
/// 模型（H.264：QP 每 +6 每帧大小约减半）：
///   需求 D(Q) = D(Q0) × 2^(-(Q-Q0)/6)，预算 B = 目标码率；低延迟码控下保住帧比例 k = min(1, B / D(Q))。
///   - 抬：k < r（iosMinFpsPct）连续 holdSec 秒 → 当前 Q 下 D/B ≈ 1/k，要 k ≥ r 需
///     ΔQ = 6 × log2(r / k)，向上取整，单次 1~6，最多到 iosQpCeil；
///   - 降：k ≥ 95% 且 实际码率 ≤ 75% 目标 连续 recoverSec 秒 → Q -= 2（不低于档位值 Q0）。
///     75% 来自：Q 降 2 码率约 ×2^(2/6)=1.26，0.75×1.26≈0.95，降完仍在预算内、不会马上又丢帧（不来回切）；
///   - 每次改完空 1 秒再判断（新编码器第一秒带关键帧，数据不准）。
final class SdFpsGuard {
    static let holdSec = 2
    static let recoverSec = 5
    static let maxStep = 6
    static let calmKeepPct = 95
    static let calmUsePct = 75

    struct Result {
        let from: Int
        let to: Int
        let reason: String
    }

    private var base = 0
    private var qpCeil = 0
    private var minPct = 80
    private var lowSec = 0
    private var calmSec = 0
    private var skip = 0

    func reset(_ p: SrtDirectParams.Plan) {
        base = p.qpPMax
        qpCeil = max(p.qpPMax, p.iosQpCeil)
        minPct = p.iosMinFpsPct
        lowSec = 0; calmSec = 0; skip = 1
    }

    /// inFrames / outFrames：这一秒送进编码器 / 编码出来的帧；curQp：当前 QP 上限
    func tick(inFrames: Int, outFrames: Int, encKbps: Int, targetKbps: Int, curQp: Int) -> Result? {
        if skip > 0 { skip -= 1; return nil }
        guard inFrames >= 5, targetKbps > 0 else { lowSec = 0; calmSec = 0; return nil }
        let keep = min(1.0, Double(outFrames) / Double(inFrames))
        let keepPct = Int((keep * 100).rounded())
        if keepPct < minPct {
            lowSec += 1; calmSec = 0
        } else if keepPct >= Self.calmKeepPct && encKbps * 100 <= targetKbps * Self.calmUsePct {
            calmSec += 1; lowSec = 0
        } else {
            lowSec = 0; calmSec = 0
        }
        if lowSec >= Self.holdSec && curQp < qpCeil {
            let need = 6 * log2(Double(minPct) / 100 / max(keep, 0.05))
            let step = min(Self.maxStep, max(1, Int(need.rounded(.up))))
            let to = min(qpCeil, curQp + step)
            lowSec = 0; calmSec = 0; skip = 1
            return Result(from: curQp, to: to,
                          reason: "出帧\(outFrames)/\(inFrames)=\(keepPct)%<\(minPct)% 连续\(Self.holdSec)s，" +
                                  "6×log2(\(minPct)%/\(keepPct)%)=+\(String(format: "%.1f", need))→+\(step)")
        }
        if calmSec >= Self.recoverSec && curQp > base {
            let to = max(base, curQp - 2)
            lowSec = 0; calmSec = 0; skip = 1
            return Result(from: curQp, to: to,
                          reason: "出帧≥\(Self.calmKeepPct)% 且码率\(encKbps)≤\(Self.calmUsePct)%目标\(targetKbps) 连续\(Self.recoverSec)s")
        }
        return nil
    }
}
