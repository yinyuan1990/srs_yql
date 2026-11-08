import SwiftUI
import WebRTC
import MediaPlayer
import AVFoundation

// MARK: - 隐藏 Home Indicator 的 Modifier（iOS 16+）
struct HideHomeIndicatorModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content
                .persistentSystemOverlays(.hidden)
        } else {
            content
        }
    }
}

// MARK: - 音量键监听管理器
class VolumeButtonManager: NSObject, ObservableObject {
    private var volumeView: MPVolumeView?
    private var volumeSlider: UISlider?
    private var volumeChangeHandler: (() -> Void)?
    private var isRestoringVolume: Bool = false
    private var lastTriggerTime: Date = Date.distantPast
    private var lastVolume: Float = 0.5
    
    private let targetVolume: Float = 0.5
    
    // 🔥 追踪 KVO 观察者是否已添加（防止 iOS 15 崩溃）
    private var isKVOObserverAdded: Bool = false
    
    func startMonitoring(onVolumeChange: @escaping () -> Void) {
        self.volumeChangeHandler = onVolumeChange
        
        // 1️⃣ 设置音频会话
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audioSession.setActive(true)
            lastVolume = audioSession.outputVolume
        } catch {
            print("❌ 音频会话设置失败: \(error)")
}

        // 2️⃣ 创建隐藏的 MPVolumeView
        volumeView = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        volumeView?.showsRouteButton = false
        volumeView?.showsVolumeSlider = true
        
        if let keyWindow = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first?.windows
            .first(where: { $0.isKeyWindow }),
           let vv = volumeView {
            keyWindow.addSubview(vv)
        }
        
        // 3️⃣ 延迟获取 slider 引用
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, let volumeView = self.volumeView else { return }
            self.volumeSlider = self.findSlider(in: volumeView)
            
            // 初始化到中间值
            let currentVolume = AVAudioSession.sharedInstance().outputVolume
            if currentVolume < 0.1 || currentVolume > 0.9 {
                self.setVolumeInternal(self.targetVolume)
            }
        }
        
        // 4️⃣ 使用 NotificationCenter 监听系统音量变化
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(volumeDidChange(_:)),
            name: NSNotification.Name("AVSystemController_SystemVolumeDidChangeNotification"),
            object: nil
        )
        
        // 5️⃣ 同时使用 KVO 作为备选方案
        if !isKVOObserverAdded {
        audioSession.addObserver(self, forKeyPath: "outputVolume", options: [.new, .old], context: nil)
            isKVOObserverAdded = true
        }
        
        print("✅ 音量键监听已启动")
                    }
    
    @objc private func volumeDidChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reason = userInfo["AVSystemController_AudioVolumeChangeReasonNotificationParameter"] as? String,
              reason == "ExplicitVolumeChange" else {
            // 忽略非用户主动调节的音量变化
            return
        }
        
        guard let newVolume = userInfo["AVSystemController_AudioVolumeNotificationParameter"] as? Float else {
            return
        }
        
        handleVolumeChange(oldVolume: lastVolume, newVolume: newVolume, source: "NotificationCenter")
    }
    
    private func handleVolumeChange(oldVolume: Float, newVolume: Float, source: String) {
        // 如果正在恢复音量，忽略
        if isRestoringVolume { return }
        
        // 防抖：距离上次触发不到 0.3 秒，忽略
        let now = Date()
        if now.timeIntervalSince(lastTriggerTime) < 0.3 { return }
        
        let diff = abs(newVolume - oldVolume)
        if diff > 0.01 {
            lastTriggerTime = now
            lastVolume = newVolume
            
            // 触发回调
            DispatchQueue.main.async {
                self.volumeChangeHandler?()
            }
            
            // 恢复到中间值
            isRestoringVolume = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self = self else { return }
                self.setVolumeInternal(self.targetVolume)
                self.lastVolume = self.targetVolume
                
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.isRestoringVolume = false
                }
            }
        }
    }
    
    private func findSlider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let slider = findSlider(in: subview) {
                return slider
            }
        }
        return nil
    }
    
    private func setVolumeInternal(_ volume: Float) {
        if let slider = volumeSlider {
            DispatchQueue.main.async {
                slider.value = volume
        }
        } else {
            MPVolumeView.setVolume(volume)
                            }
    }
    
    func stopMonitoring() {
        NotificationCenter.default.removeObserver(self, name: NSNotification.Name("AVSystemController_SystemVolumeDidChangeNotification"), object: nil)
        
        // 🔥 只有在 KVO 观察者已添加时才移除（防止 iOS 15 崩溃）
        if isKVOObserverAdded {
        AVAudioSession.sharedInstance().removeObserver(self, forKeyPath: "outputVolume")
            isKVOObserverAdded = false
        }
        
        volumeView?.removeFromSuperview()
        volumeView = nil
        volumeSlider = nil
    }
    
    // 🔥 确保对象销毁时清理 KVO 观察者（防止 iOS 15 崩溃）
    deinit {
        if isKVOObserverAdded {
            AVAudioSession.sharedInstance().removeObserver(self, forKeyPath: "outputVolume")
        }
        NotificationCenter.default.removeObserver(self)
        }
    
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "outputVolume" {
            guard let newVolume = change?[NSKeyValueChangeKey.newKey] as? Float else { return }
            let oldVolume = change?[NSKeyValueChangeKey.oldKey] as? Float ?? lastVolume
            
            handleVolumeChange(oldVolume: oldVolume, newVolume: newVolume, source: "KVO")
        }
    }
}

extension MPVolumeView {
    static func setVolume(_ volume: Float) {
        let volumeView = MPVolumeView(frame: .zero)
        
        // 方法1：直接查找 slider
        if let slider = volumeView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            DispatchQueue.main.async {
                slider.value = volume
                            }
            return
        }
        
        // 方法2：使用私有API（备选方案）
        let selector = NSSelectorFromString("setVolume:")
        if volumeView.responds(to: selector) {
            volumeView.perform(selector, with: volume)
        }
    }
}

// MARK: - 自定义滑块组件（黄色圆形拖块）
struct CustomSlider: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let displayText: String
    let onChanged: ((Double) -> Void)?
    
    init(label: String, value: Binding<Double>, range: ClosedRange<Double>, displayText: String? = nil, onChanged: ((Double) -> Void)? = nil) {
        self.label = label
        self._value = value
        self.range = range
        self.displayText = displayText ?? String(format: "%.2f", value.wrappedValue)
        self.onChanged = onChanged
    }
    
    var body: some View {
        HStack(spacing: 20) {
            // 标签
            Text(label)
                .font(.system(size: 14))
                .foregroundColor(Color(hex: "1A1A1A"))
                .frame(width: 42, alignment: .leading)
            
            // 滑块
            GeometryReader { geometry in
                let sliderWidth = geometry.size.width
                let progress = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
                let thumbX = sliderWidth * CGFloat(progress)
                
                ZStack(alignment: .leading) {
                    // 背景轨道
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color(hex: "DBDBE0"))
                        .frame(height: 4)
                    
                    // 进度填充
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color(hex: "008BFF"))
                        .frame(width: max(0, thumbX), height: 4)
                    
                    // 黄色圆形拖块
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color(hex: "FFD65B"), Color(hex: "FBAC00")],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 16, height: 16)
                        .shadow(color: Color(hex: "FBAC00").opacity(0.5), radius: 1, x: 0, y: 2)
                        .offset(x: max(0, min(thumbX - 8, sliderWidth - 16)))
                        .gesture(
                            DragGesture()
                                .onChanged { gesture in
                                    let newProgress = min(max(0, gesture.location.x / sliderWidth), 1)
                                    let newValue = range.lowerBound + (range.upperBound - range.lowerBound) * Double(newProgress)
                                    value = newValue
                                    onChanged?(newValue)
                                }
                        )
                }
            }
            .frame(height: 16)
            
            // 值显示
            Text(displayText)
                .font(.system(size: 14))
                .foregroundColor(Color(hex: "1A1A1A"))
                .frame(width: 60, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .frame(height: 20)
    }
}

// MARK: - 清晰度单选按钮
struct QualityRadioButton: View {
    let profile: LadderProfile
    let isSelected: Bool
    let action: () -> Void
    
    private var profileName: String {
        switch profile {
        case .p1440: return level5DisplayName()
        case .p4k: return "超高清"
        case .ultra: return "超高帧"
        case .high: return "超清"
        case .standard: return "高清"
        case .low: return "超低网"
        }
    }
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                ZStack {
                    Circle()
                        .stroke(isSelected ? Color(hex: "1197D6") : Color(hex: "999999"), lineWidth: 1)
                        .frame(width: 15, height: 15)
                    
                    if isSelected {
                        Circle()
                            .fill(Color(hex: "1197D6"))
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(width: 16, height: 16)
                
                Text(profileName)
                    .font(.system(size: 10))
                    .foregroundColor(Color(hex: "1A1A1A"))
            }
        }
        .buttonStyle(PlainButtonStyle())
    }
}

// MARK: - 右侧操作面板（滑块控件）
struct SettingsPanelView: View {
    @ObservedObject var rtc: WebRTCManager
    
    // 本地 UI 状态（仅显示用）
    @State private var exposureValue: Double = 240  // 曝光：60-600（与后端 cjfps 同步）
    @State private var focusValue: Double = 0.5    // 焦距：0.00-1.00
    @State private var fluencyValue: Double = 100  // 流畅：0-100
    @State private var brightnessValue: Double = 0 // 亮度：-2.00 到 8.00
    @State private var selectedProfile: LadderProfile = .standard  // 清晰度（仅 UI）
    
    var body: some View {
        VStack(spacing: 0) {
            // 内部灰色卡片
            VStack(spacing: 12) {
                // 曝光滑块（与后端 cjfps 同步，范围 60-600）
                CustomSlider(
                    label: "曝光",
                    value: $exposureValue,
                    range: 60...600,
                    displayText: String(format: "%.0f", exposureValue)
                )
                
                // 分隔线
                Rectangle()
                    .fill(Color.white)
                    .frame(height: 1)
                
                // 焦距滑块（仅 UI 显示，与后端同步，不实际应用）
                CustomSlider(
                    label: "焦距",
                    value: $focusValue,
                    range: 0...1,
                    displayText: String(format: "%.2f", focusValue)
                )
                
                // 分隔线
                Rectangle()
                    .fill(Color.white)
                    .frame(height: 1)
                
                // 流畅滑块（右边始终显示"清晰"）
                CustomSlider(
                    label: "流畅",
                    value: $fluencyValue,
                    range: 0...100,
                    displayText: "清晰"
                )
                
                // 分隔线
                Rectangle()
                    .fill(Color.white)
                    .frame(height: 1)
                
                // 亮度滑块
                CustomSlider(
                    label: "亮度",
                    value: $brightnessValue,
                    range: -2...8,
                    displayText: String(format: "%.2f", brightnessValue)
                )
                
                // 分隔线
                Rectangle()
                    .fill(Color.white)
                    .frame(height: 1)
                
                // 档位选择（仅 UI 效果，不实际调用，与后端同步）
                HStack(spacing: 12) {
                        // 1920×1440 是 SRT码档（属于 SRT全码，PC 选、手机照常推），和 2K/4K 一样苹果手机界面不显示
                        
                        QualityRadioButton(
                            profile: .standard,
                            isSelected: selectedProfile == .standard,
                            action: { selectedProfile = .standard }  // 仅 UI 效果
                        )
                        
                        QualityRadioButton(
                            profile: .high,
                            isSelected: selectedProfile == .high,
                            action: { selectedProfile = .high }  // 仅 UI 效果
                        )
                        
                        QualityRadioButton(
                            profile: .p4k,
                            isSelected: selectedProfile == .p4k,
                            action: { selectedProfile = .p4k }  // 仅 UI 效果
                        )
                        
                        QualityRadioButton(
                            profile: .ultra,
                            isSelected: selectedProfile == .ultra,
                            action: { selectedProfile = .ultra }  // 仅 UI 效果
                        )

                        QualityRadioButton(
                            profile: .low,
                            isSelected: selectedProfile == .low,
                            action: { selectedProfile = .low }  // 仅 UI 效果
                        )

                    Spacer()
                }
                .padding(.horizontal, 18)
                .frame(height: 20)
                .onChange(of: rtc.currentProfile, perform: { newProfile in
                    // 后端 STOMP 下发时同步 UI
                    selectedProfile = newProfile
                })
            }
            .padding(.vertical, 20)
            .background(Color(hex: "F4F4F8"))
            .cornerRadius(12)
        }
        .padding(16)
        .background(Color.white)
        .cornerRadius(16, corners: [.topLeft, .topRight])
        .onAppear {
            // 同步后端数据
            exposureValue = Double(rtc.cjfpsValue)  // 🔥 曝光与后端 cjfps 同步
            focusValue = Double(rtc.focusDistance)
            selectedProfile = rtc.currentProfile
        }
        .onChange(of: rtc.cjfpsValue, perform: { newCjfps in
            // 🔥 后端下发 cjfps 时同步 UI
            exposureValue = Double(newCjfps)
        })
        .onChange(of: rtc.focusDistance, perform: { newFocus in
            // 后端下发时同步 UI
            focusValue = Double(newFocus)
        })
    }
}

// MARK: - 小组件：底部控制面板（只保留清晰度）
struct ControlPanelView: View {
    @ObservedObject var rtc: WebRTCManager
    
    // 档位名称（简短）
    private func profileName(_ p: LadderProfile) -> String {
        switch p {
        case .p1440: return level5DisplayName()
        case .p4k: return "超高清"
        case .ultra: return "超高帧"
        case .high: return "超清"
        case .standard: return "高清"
        case .low: return "超低网"
        }
    }

    // MARK: - ⭐ §53.9 会员已开通的档位标绿
    //
    // 会员等级与档位的对应（用户口径：**等级1 高清会员对应前端 2 个档位**）：
    //   等级1 高清会员   → 超低网 + 高清            （2 档）
    //   等级2 超清会员   → 上面 + 超清              （3 档）
    //   等级3 超高清会员 → 上面 + 超高清            （4 档）
    //   等级4 超高帧会员 → 上面 + 超高帧            （5 档，全开）
    // 即 `档位门槛 <= 会员等级` 即为已开通；超低网与高清同为门槛 1。
    private func profileRequiredLevel(_ p: LadderProfile) -> Int {
        switch p {
        case .low:      return 1   // 超低网：与高清同属等级1
        case .standard: return 1   // 高清
        case .high:     return 2   // 超清
        case .p4k:      return 3   // 超高清
        case .ultra:    return 4   // 超高帧
        case .p1440:    return 5   // 1920×1440 是 SRT码档，不看等级（见 isProfileUnlocked）
        }
    }

    /// 该档位是否已随会员开通（未激活=一个都不算开通，不标绿）
    private func isProfileUnlocked(_ p: LadderProfile) -> Bool {
        // 1920×1440 是 SRT码档：开通原画质（SRT全码）才算开通
        if p == .p1440 { return UserDefaults.standard.bool(forKey: "srt_full") }
        guard UserDefaults.standard.bool(forKey: "activated") else { return false }
        let level = UserDefaults.standard.integer(forKey: "activation_level")
        return profileRequiredLevel(p) <= level
    }

    var body: some View {
        // ✅ 横屏模式：水平排列
        HStack(spacing: 16) {
            // 档位切换（清晰度）
            HStack(spacing: 6) {
                // ⭐ 2026-08-01 用户要求：主页档位「超高清」「超高帧」互换显示位置（名称/等级不变，仅顺序）
                // 1920×1440 是 SRT码档（属于 SRT全码，PC 选、手机照常推），和 2K/4K 一样苹果手机界面不显示
                ForEach([LadderProfile.standard, .high, .ultra, .p4k, .low], id: \.self) { profile in
                    let selected = (rtc.currentProfile == profile)
                    let unlocked = isProfileUnlocked(profile)
                    Button(action: {
                        rtc.applyProfile(profile)
                    }) {
                        Text(profileName(profile))
                            .font(.system(size: 10, weight: selected ? .bold : .regular))
                            .foregroundColor(selected ? .yellow : .white)
                            .frame(width: 40, height: 30)
                            // 选中仍是蓝底（保持原有辨识）；未选中但已随会员开通 → 绿底标注
                            .background(selected ? Color.blue.opacity(0.8)
                                                 : (unlocked ? Color.green.opacity(0.55)
                                                             : Color.black.opacity(0.6)))
                            .cornerRadius(6)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .background(Color.clear)  // 🔥 确保没有默认白色背景
    }
}

// MARK: - 亮度调节滑块（用DragGesture实现，和CustomSlider一样不卡）
struct BrightnessSliderView: View {
    @State private var brightness: Double = 0.5

    var body: some View {
        HStack(spacing: 8) {
            Text("亮度")
                .font(.system(size: 10))
                .foregroundColor(.white)
                .frame(width: 28)

            GeometryReader { geometry in
                let sliderWidth = geometry.size.width
                let progress = brightness
                let thumbX = sliderWidth * CGFloat(progress)

                ZStack(alignment: .leading) {
                    // 背景轨道
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color.white.opacity(0.3))
                        .frame(height: 4)

                    // 进度填充
                    RoundedRectangle(cornerRadius: 24)
                        .fill(Color.white)
                        .frame(width: max(0, thumbX), height: 4)

                    // 圆形拖块
                    Circle()
                        .fill(Color.white)
                        .frame(width: 16, height: 16)
                        .shadow(color: Color.black.opacity(0.3), radius: 2, x: 0, y: 1)
                        .offset(x: max(0, min(thumbX - 8, sliderWidth - 16)))
                }
                // 整个轨道区域都可拖动（不只是小圆点）
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let newProgress = min(max(0, gesture.location.x / sliderWidth), 1)
                            brightness = newProgress
                            UIScreen.main.brightness = CGFloat(newProgress)
                        }
                )
            }
            .frame(height: 30)  // 加大触摸区域

            Text("\(Int(brightness * 100))%")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white)
                .frame(width: 32)
        }
        .onAppear {
            brightness = Double(UIScreen.main.brightness)
        }
    }
}

/// 块式通知观察者（addObserver(forName:object:queue:using:)）的 token 集中存放。
/// NotificationCenter 会强引用这些闭包，而闭包捕获了本页的 rtc（WebRTCManager）；
/// `removeObserver(self)` 对 struct 视图无效，取不掉它们 —— 每进一次推流页就多留一份，
/// 老的 WebRTCManager 被一直持住，照样收 PC 的切档 / 改参指令去动相机，新实例就「切不上档」。
final class NotificationTokenBag {
    private var tokens: [NSObjectProtocol] = []
    func add(_ token: NSObjectProtocol) { tokens.append(token) }
    func removeAll() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
    }
    deinit { removeAll() }
}

// MARK: - 主视图
struct ContentView: View {
    @StateObject var rtc = WebRTCManager()
    /// 本页注册的块式通知观察者，离开推流页时按 token 全部移除
    @State private var noteTokens = NotificationTokenBag()
    @ObservedObject var h265 = H265Support.shared   // ⭐ H265：左上角编码显示（H264/H265）

    // ⭐ §53.2 左上角 PC 状态：在线（PC_PRESENCE 心跳）× 在看（拉流心跳）两两组合。
    //   绿=在线且出画面；橙=在线但没画面（→ 查拉流/协商，不是账号或网络问题）；红=对方没上线。
    private var pcStatusText: String {
        if !rtc.pcOnline && !rtc.viewerConnected { return "PC未上线" }
        // ⭐ 2026-08-01 用户拍板：主页**不显示**观看端数量（此前把"不能显示数量"理解反了加了台数，撤掉）
        return rtc.viewerConnected ? "PC在线·在看" : "PC在线·未出画面"
    }
    private var pcStatusColor: Color {
        if !rtc.pcOnline && !rtc.viewerConnected { return .red }
        return rtc.viewerConnected ? .green : .orange
    }
    @EnvironmentObject var appState: AppState
    @Environment(\.scenePhase) private var scenePhase  // ✅ App 生命周期

    // UI
    @State private var showControls: Bool = true
    @State private var isBlackout: Bool = false
    @State private var savedBrightness: CGFloat? = nil
    /// 黑屏模式中间小灯泡打开的手电筒（闪光灯常亮）
    @State private var torchOn: Bool = false
    
    // 🔥 滑动黑屏：同一方向滑动5次触发
    @State private var swipeCount: Int = 0
    @State private var lastSwipeTime: Date = Date()
    @State private var lastSwipeDirection: String = ""  // "up"/"down"/"left"/"right"
    
    // 导航到个人中心
    @State private var showingProfile: Bool = false
    // 个人中心是 fullScreenCover：盖上时本页会收到 onDisappear、关掉时收到 onAppear，
    //   这两次不能当成离开 / 重新进入推流页（否则停推流 + 断 WebSocket = PC 掉线）
    @State private var coveredByProfile: Bool = false
    @State private var profileLoggingOut: Bool = false

    // ✅ 自动推流状态
    @State private var isCameraReady = false
    @State private var isWebSocketConnected = false
    @State private var hasAutoPublished = false  // 防止重复推流
    @State private var autoPublishRetryCount = 0  // 自动推流重试次数
    
    // ✅ 音量键监听
    @StateObject private var volumeButtonManager = VolumeButtonManager()
    
    // ✅ 休眠/唤醒防抖
    @State private var isSleepWakeInProgress: Bool = false
    
    // ✅ 自动推流防抖（防止多次调用startPublish导致SRS返回400错误）
    @State private var isAutoPublishInProgress: Bool = false

    // 🔥 试用结束弹框
    @State private var showTrialEndAlert: Bool = false
    @State private var trialEndMessage: String = ""
    @State private var isTrialEnded: Bool = false

    // ⭐ §71 被另一台手机顶下线弹框
    @State private var showKickedAlert: Bool = false
    @State private var kickedMessage: String = ""

    // ⭐ 需求#13（2026-07-31）：版本更新提示（登录响应带的最新版本 ≠ 本地版本 → 推流前弹一次，软提示）
    @State private var showUpdatePrompt: Bool = false
    @State private var updatePromptText: String = ""
    @State private var updatePromptShown: Bool = false

    // ⭐ §56.11（2026-08-06）：留言未读回复弹框（登录后拉一次；点「已读」后端置已读，之后不再弹）
    @State private var showUnreadRepliesAlert: Bool = false
    @State private var unreadRepliesText: String = ""
    @State private var unreadRepliesChecked: Bool = false
    // ⭐ §59（2026-08-12）：登录广告弹框（后台可编辑 HTML，WKWebView 展示；点「已读」本地记 version 不再弹，后台改内容会重新弹）
    @State private var showLoginAdSheet: Bool = false
    @State private var loginAdTitle: String = "公告"
    @State private var loginAdVersion: Int = 0
    @State private var loginAdChecked: Bool = false
    // ⭐ §98（2026-09-20）：邀请/时长奖励活动弹层不再在推流页弹（会员/非会员一律），统一搬到「我的」页（ProfileView §95）。

    /// 采集实验面板（format/颜色滑块）— 隐藏 UI，保留代码
    private let showCaptureExperimentPanel = false
    
    // 🔥 激活页面
    @State private var showingActivation: Bool = false
    
    // 🔥 防止重复弹框（TryDisconnect 每秒都会收到）
    // 记录已弹框的阶段号，只有新阶段结束时才弹框
    @State private var lastShownStageEnded: Int = 0

    /// 黑屏中连点两下小灯泡 → 亮屏（和滑 20 次亮屏一样）
    private func exitBlackout() {
        guard isBlackout else { return }
        withAnimation(.easeInOut(duration: 0.2)) { isBlackout = false }
        restoreFromBlackout()
    }

    /// 灯泡灰度（后台 App配置，登录时落盘，0~100，默认 80）
    private var bulbOpacity: Double {
        Double(UserDefaults.standard.object(forKey: "blackout_bulb_opacity") as? Int ?? 80) / 100
    }

    /// 点一下灯泡：开 / 关手电筒。后台关了手电筒或亮度为 0 时点了不亮
    private func toggleTorch() {
        if torchOn {
            torchOn = rtc.capturer?.setTorch(false) ?? false
            return
        }
        let enabled = UserDefaults.standard.object(forKey: "blackout_torch_enabled") as? Bool ?? true
        let level = UserDefaults.standard.object(forKey: "blackout_torch_level") as? Int ?? 100
        guard enabled, level > 0 else { return }
        torchOn = rtc.capturer?.setTorch(true, level: Float(level) / 100) ?? false
    }

    /// 离开黑屏：关手电筒、恢复亮度
    private func restoreFromBlackout() {
        if torchOn { rtc.capturer?.setTorch(false); torchOn = false }
        if let b = savedBrightness {
            UIScreen.main.brightness = b
            savedBrightness = nil
        }
    }


    // 档位名称
    private func profileDisplayName(_ p: LadderProfile) -> String {
        switch p {
        case .p1440: return level5DisplayName()
        case .p4k: return "超高清"
        case .ultra: return "超高帧"
        case .high: return "超清"
        case .standard: return "高清"
        case .low: return "超低网"
        }
    }

    private func captureExperimentPanel() -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Picker("Range", selection: $rtc.captureRangeMode) {
                    ForEach(CaptureRangeMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Picker("Binning", selection: $rtc.captureBinningMode) {
                    ForEach(CaptureBinningMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            Button("应用采集格式") {
                rtc.applyCaptureExperimentFormat()
            }
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(.black)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(Color.yellow)
            .cornerRadius(6)

            CaptureColorSliderView(
                title: "冷暖",
                value: $rtc.wbTemperature,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "黄/琥珀",
                value: $rtc.wbAmber,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "绿紫",
                value: $rtc.wbTint,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "红",
                value: $rtc.wbRed,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "绿",
                value: $rtc.wbGreen,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "蓝",
                value: $rtc.wbBlue,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "黑",
                value: $rtc.wbBlack,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )
            CaptureColorSliderView(
                title: "白",
                value: $rtc.wbWhite,
                remoteSyncToken: rtc.captureColorRemoteTick,
                onLocalCommit: { rtc.applyCaptureColorAdjustment() }
            )

            HStack(spacing: 8) {
                Button("应用颜色") {
                    rtc.applyCaptureColorAdjustment()
                }
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(Color.white.opacity(0.85))
                .foregroundColor(.black)
                .cornerRadius(6)

                Button("重置颜色") {
                    rtc.resetCaptureColorAdjustment()
                }
                .frame(maxWidth: .infinity, minHeight: 26)
                .background(Color.white.opacity(0.35))
                .foregroundColor(.white)
                .cornerRadius(6)
            }
            .font(.system(size: 11, weight: .medium))
        }
        .padding(8)
        .background(Color.black.opacity(0.55))
        .cornerRadius(8)
    }

    var body: some View {
        ZStack {
            // 🔥 底层黑色背景，确保没有白边
            Color.black
                .ignoresSafeArea(.all)
            
            // 预览（旋转90度，将横屏画面竖屏显示）
            GeometryReader { geo in
                WebRTCPreview(view: rtc.localView)
                    .frame(width: geo.size.height, height: geo.size.width)
                    .rotationEffect(.degrees(90))
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .ignoresSafeArea()
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.25)) { showControls.toggle() }
            }

            // PC 连接 + 白平衡状态（左上角，始终显示）
            VStack {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        // ⭐ §53.2：「在线」与「在看」拆成两段，别再用一个灯表达两件事。
                        //   以前这行只看拉流心跳（PC 只在有画面时才发），PC 登录着但没画面
                        //   会显示「PC未连接」——把故障现象说成了对方没上线，现场没法判断。
                        //   现在：绿=在线且在看 / 橙=在线但没出画面（问题在拉流侧）/ 红=真没上线。
                        HStack(spacing: 4) {
                            Circle()
                                .fill(pcStatusColor)
                                .frame(width: 7, height: 7)
                            Text(pcStatusText)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(pcStatusColor)
                        }
                        // ⭐ 切网重连中（P2P）：过程可视化，PC 心跳恢复后自动消失
                        if rtc.p2pReconnecting && !rtc.viewerConnected {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(Color.yellow)
                                    .frame(width: 7, height: 7)
                                Text("网络切换重连中…")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(.yellow)
                            }
                        }
                        HStack(spacing: 4) {
                            Circle()
                                .fill(rtc.whiteBalanceIsAuto ? Color.cyan : Color.orange)
                                .frame(width: 7, height: 7)
                            Text("白平衡:\(rtc.whiteBalanceStatusText)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(rtc.whiteBalanceIsAuto ? .cyan : .orange)
                        }
                        // ⭐ §57.3（对齐 PC 的 §56.28b）：编码显示**故意**恒为 H265（障眼，不暴露真实
                        //   会话编码）。真实编码看日志/内部状态（H265Support.effectiveCodec），面板仅供外人看。
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                            Text("编码:H265")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(8)
                    .padding(.top, 52)
                    .padding(.leading, 10)
                    Spacer()
                }
                Spacer()
            }

            // 顶部导航栏
            if showControls {
                VStack(spacing: 0) {
                    // 顶部导航栏背景
                    HStack {
                        // 左边 - 关闭按钮
                        Button(action: {
                            // 退出推流页前清理资源
                            // BackgroundAudioManager.shared.stopBackgroundKeepAlive()  // 🔊 审核隐藏
                            if rtc.isPublishing { print("⚠️ [原因] 点击返回按钮"); rtc.stopPublish() }
                            WebSocketManager.shared.disconnect()
                            if !rtc.isCameraSleeping { rtc.sleepCamera() }
                            appState.navigateBack()
                        }) {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(Color(hex: "1A1A1A"))
                                .frame(width: 28, height: 28)
                                .background(Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        
                        Spacer()
                        
                        // 中间 - 标题
                        Text("主页")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundColor(Color(hex: "1A1A1A"))
                        
                        Spacer()
                        
                        // 右边 - 设置 + 我的
                        HStack(spacing: 12) {
                            // 设置图标
                            Button(action: {
                                showingProfile = true
                            }) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 18))
                                    .foregroundColor(Color(hex: "1A1A1A"))
                                    .frame(width: 28, height: 28)
                            }
                            
                            // 我的
                            Button(action: {
                                showingProfile = true
                            }) {
                                Text("我的")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(Color(hex: "1A1A1A"))
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(height: 44)
                    .background(Color(hex: "FAFAFA"))
                    
                    Spacer()
                }
                .padding(.top, 44) // 状态栏高度
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            
            // 底部操作面板（镜头变倍 + 清晰度 + 摄像头切换）
            if showControls {
                VStack(spacing: 0) {
                    Spacer()
                    
                    VStack(spacing: 10) {
                        // 🔍 屏幕亮度调节
                        BrightnessSliderView()
                            .padding(.horizontal, 16)

                        if showCaptureExperimentPanel {
                            captureExperimentPanel()
                                .padding(.horizontal, 16)
                        }

                        // 档位（可点击切换UI高亮，不发后端）+ 摄像头切换
                        HStack(spacing: 6) {
                            // 档位按钮（仅UI切换，不发送后端）
                            // ⭐ 2026-08-01 用户要求：主页档位「超高清」「超高帧」互换显示位置（名称/等级不变，仅顺序）
                            ForEach([LadderProfile.low, .standard, .high, .ultra, .p4k], id: \.self) { profile in   // 1920×1440 同上，界面不显示
                                Button(action: {
                                    // 仅切换UI显示，不实际切换档位
                                    rtc.currentProfile = profile
                                }) {
                                    Text(profileDisplayName(profile))
                                        .font(.system(size: 10, weight: rtc.currentProfile == profile ? .bold : .regular))
                                        .foregroundColor(rtc.currentProfile == profile ? .yellow : .white)
                                        .frame(width: 40, height: 30)
                                        .background(rtc.currentProfile == profile ? Color.blue.opacity(0.8) : Color.black.opacity(0.6))
                                        .cornerRadius(6)
                                }
                            }
                            
                            // 分隔线
                            Rectangle()
                                .fill(Color.white.opacity(0.3))
                                .frame(width: 1, height: 20)
                            
                            // 摄像头切换
                            Button(action: {
                                rtc.toggleCamera()
                            }) {
                                Text("切换")
                                    .font(.system(size: 10, weight: .regular))
                                    .foregroundColor(.white)
                                    .frame(width: 40, height: 30)
                                    .background(Color.black.opacity(0.6))
                                    .cornerRadius(6)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 40)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            // 黑幕层：中间一个灰色小灯泡（灰度后台可调，默认 80%），点一下开 / 关手电筒，连点两下亮屏（黑幕本身不吃触摸，滑动亮屏照旧）
            if isBlackout {
                Color.black.ignoresSafeArea().allowsHitTesting(false)
                Image(systemName: torchOn ? "lightbulb.fill" : "lightbulb")
                    .font(.system(size: 28))
                    .foregroundColor(Color.gray.opacity(bulbOpacity))
                    .frame(width: 64, height: 64)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { exitBlackout() }
                    .onTapGesture(count: 1) { toggleTorch() }
            }
            
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)  // 🔥 确保填满整个屏幕
        .background(Color.black.ignoresSafeArea(.all))     // 🔥 黑色背景忽略所有安全区域
        .ignoresSafeArea(.all)                             // 🔥 ZStack 本身也忽略安全区域
        .statusBar(hidden: isBlackout)                     // 🔥 黑屏时隐藏状态栏
        .modifier(HideHomeIndicatorModifier())             // 🔥 隐藏 Home Indicator（iOS 16+）
        .onAppear {
            print("🚀 ContentView.onAppear")
            if coveredByProfile {
                coveredByProfile = false
                if profileLoggingOut { return }
                print("📱 从个人中心回到推流页：推流照旧，不重置")
                if rtc.isCameraSleeping { rtc.wakeCamera() }   // 个人中心去扫码时相机被休眠
                AppDelegate.orientationLock = .portrait
                UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
                UIViewController.attemptRotationToDeviceOrientation()
                UIApplication.shared.isIdleTimerDisabled = true
                if !WebSocketManager.shared.isConnected,
                   let deviceId = UserDefaults.standard.string(forKey: "device_id"), !deviceId.isEmpty {
                    WebSocketManager.shared.connect(deviceId: deviceId)
                }
                return
            }
            // 本实例就是当前推流页的那一个（复用时把 onDisappear 卸掉的监听装回来）
            rtc.reactivateOnEnter()
            rtc.localView.backgroundColor = .black
            rtc.localView.isOpaque = true
            rtc.localView.contentMode = .scaleAspectFill
            if isBlackout {
                isBlackout = false
            }
            if torchOn { rtc.capturer?.setTorch(false); torchOn = false }
            if let b = savedBrightness {
                UIScreen.main.brightness = b
                savedBrightness = nil
            }

            // 🔊 审核隐藏 - 后台保活
            // BackgroundAudioManager.shared.startBackgroundKeepAlive()
            
            // 清理旧状态
            if rtc.isCameraSleeping { rtc.wakeCamera() }
            if rtc.isPublishing { print("⚠️ [原因] 重新进入推流页清理旧状态"); rtc.stopPublish() }
            
            // 重置状态
            hasAutoPublished = false
            isCameraReady = false
            autoPublishRetryCount = 0
            lastShownStageEnded = 0
            
            // 检查试用状态
            let trialRequired = UserDefaults.standard.bool(forKey: "trial_required")
            let trialEnded = UserDefaults.standard.bool(forKey: "trial_ended")
            let activated = UserDefaults.standard.bool(forKey: "activated")
            let isTrialExpired = trialRequired && !activated && trialEnded
            
            if isTrialExpired {
                WebSocketManager.shared.disconnect()
            }
            
            // 加载 streamKey
            if let permanentToken = UserDefaults.standard.string(forKey: "permanent_token"), !permanentToken.isEmpty {
                rtc.updateStreamKey(permanentToken)
            }
            
            // 竖屏锁定
            AppDelegate.orientationLock = .portrait
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            UIApplication.shared.isIdleTimerDisabled = true
            
            // 🔥 试用已结束 - 不进入推流，直接弹框提示
            if isTrialExpired {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.lastShownStageEnded = 6
                    self.trialEndMessage = "试用已结束，请扫码绑定设备后继续使用"
                    self.isTrialEnded = true
                    self.showTrialEndAlert = true
                }
                // 🔥 不启动摄像头和推流
                return
            }

            // ⭐ 需求#13：推流前版本检查（软提示，一次会话只弹一次；后台未配置=空串则跳过）
            let latestIos = UserDefaults.standard.string(forKey: "latest_ios_version") ?? ""
            let localVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            if !updatePromptShown && !latestIos.isEmpty && !localVer.isEmpty && latestIos != localVer {
                updatePromptShown = true
                updatePromptText = "发现新版本 v\(latestIos)（当前 v\(localVer)），请更新后使用"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.showUpdatePrompt = true
                }
            }

            // ⭐ §56.11：登录后拉未读留言回复（一次会话只查一次；有未读则弹框，点「已读」后不再弹）
            if !unreadRepliesChecked {
                unreadRepliesChecked = true
                let uid = UserDefaults.standard.integer(forKey: "user_id")
                if uid > 0 {
                    Task {
                        do {
                            let replies = try await APIService.shared.getUnreadReplies(userId: uid)
                            if !replies.isEmpty {
                                let text = replies.map { r -> String in
                                    var lines: [String] = []
                                    if let m = r.messageContent, !m.isEmpty { lines.append("我：\(m)") }
                                    lines.append("回复：\(r.content ?? "")")
                                    let time = (r.createdAt ?? "").replacingOccurrences(of: "T", with: " ").prefix(16)
                                    lines.append("—— \(r.adminName ?? "客服") \(time)")
                                    return lines.joined(separator: "\n")
                                }.joined(separator: "\n\n")
                                await MainActor.run {
                                    self.unreadRepliesText = text
                                    self.showUnreadRepliesAlert = true
                                }
                            }
                        } catch {
                            print("⚠️ [UnreadReplies] 拉取失败: \(error)")
                        }
                    }
                }
            }

            // ⭐ §59：登录后拉广告配置（公开接口，一次会话只查一次）——enabled 且 version != 本地已读version → 弹广告框
            if !loginAdChecked {
                loginAdChecked = true
                Task {
                    do {
                        let ad = try await APIService.shared.getLoginAd()
                        let version = Int(ad.version ?? 0)
                        if ad.enabled == true && version > 0 {
                            let readVersion = UserDefaults.standard.integer(forKey: "login_ad_read_version")
                            if version != readVersion {
                                await MainActor.run {
                                    self.loginAdTitle = ad.title ?? "公告"
                                    self.loginAdVersion = version
                                    self.showLoginAdSheet = true
                                }
                            }
                        }
                    } catch {
                        print("⚠️ [LoginAd] 拉取失败: \(error)")
                    }
                }
            }

            // ⭐ §98（2026-09-20）：推流页不再拉/弹邀请活动弹层（会员与非会员均在「我的」页弹，见 ProfileView §95）。

            // 延迟启动摄像头
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                rtc.startPreviewIfNeeded()
            }
            
            // 重进推流页先清掉上一轮的观察者（必须在本轮所有注册之前），避免同一条指令被多份闭包处理
            noteTokens.removeAll()

            // 注册自动推流监听
            setupAutoPublishing()
            
            // 检查 WebSocket 连接
            if WebSocketManager.shared.isConnected {
                isWebSocketConnected = true
            } else {
                isWebSocketConnected = false
                if let deviceId = UserDefaults.standard.string(forKey: "device_id"), !deviceId.isEmpty {
                    WebSocketManager.shared.connect(deviceId: deviceId)
                }
            }
            
            // 兜底检查
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                if !self.rtc.isPublishing && !self.hasAutoPublished {
                    self.tryAutoPublish()
                }
            }
            
            // 监听退出登录通知
            noteTokens.add(NotificationCenter.default.addObserver(
                forName: NSNotification.Name("StopPublishBeforeLogout"),
                object: nil,
                queue: .main
            ) { _ in
                // BackgroundAudioManager.shared.stopBackgroundKeepAlive()  // 🔊 审核隐藏
                if rtc.isPublishing { print("⚠️ [原因] 退出登录停止推流"); rtc.stopPublish() }
                // 从个人中心退出：本页被盖住时 onDisappear 没做清理，这里补上
                profileLoggingOut = true
                rtc.stopWhiteBalanceStatusPolling()
                if !rtc.isCameraSleeping { rtc.sleepCamera() }
                noteTokens.removeAll()
                rtc.teardownOnLeave()
            })
            
            // ⭐ §53.4-定稿：§52.6 的「非同 WiFi → 退回登录页让用户改线路」已废弃。
            //   线路现在由系统在推流前按网络关系自动决定（SessionPolicy），跨网直接走多人线路，
            //   不需要用户做任何事。这个通知已无人发送，保留空观察者仅为回滚方便。
            noteTokens.add(NotificationCenter.default.addObserver(
                forName: NSNotification.Name("P2PNotSameWifi"),
                object: nil,
                queue: .main
            ) { _ in
                print("ℹ️ [线路] 收到已废弃的 P2PNotSameWifi 通知（§53.4 改为自动重新协商），忽略")
            })
            
            // 监听扫码前释放摄像头通知
            noteTokens.add(NotificationCenter.default.addObserver(
                forName: NSNotification.Name("ReleaseCameraForScanner"),
                object: nil,
                queue: .main
            ) { _ in
                if !rtc.isCameraSleeping { rtc.sleepCamera() }
            })
            
            // 启动音量键监听
            volumeButtonManager.startMonitoring { [weak rtc] in
                guard let rtc = rtc else { return }
                DispatchQueue.main.async {
                    if self.isSleepWakeInProgress { return }
                    self.isSleepWakeInProgress = true
                    
                    if rtc.isCameraSleeping {
                        rtc.wakeCamera()
                    } else {
                        rtc.sleepCamera()
                    }
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.isSleepWakeInProgress = false
                    }
                }
            }

            rtc.startWhiteBalanceStatusPolling()
        }
        .onDisappear {
            if showingProfile && !profileLoggingOut {
                coveredByProfile = true
                print("🚪 ContentView 被个人中心盖住：推流 / WebSocket / 相机照旧")
                return
            }
            print("🚪 ContentView.onDisappear: 清理资源")
            if torchOn { rtc.capturer?.setTorch(false); torchOn = false }
            rtc.stopWhiteBalanceStatusPolling()
            
            // 兜底资源清理
            if rtc.isPublishing { print("⚠️ [原因] onDisappear兜底清理"); rtc.stopPublish() }
            if WebSocketManager.shared.isConnected { WebSocketManager.shared.disconnect() }
            if !rtc.isCameraSleeping { rtc.sleepCamera() }
            
            // 恢复方向
            AppDelegate.orientationLock = .all
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
            UIApplication.shared.isIdleTimerDisabled = false

            // 移除通知观察者（按 token，removeObserver(self) 对 struct 视图取不掉块式观察者）
            noteTokens.removeAll()
            // 本页的 WebRTCManager 到此为止：卸监听 + 停定时器，
            // 即使实例被别处持住也不会再处理 PC 指令、不会再去动相机
            rtc.teardownOnLeave()
            
            volumeButtonManager.stopMonitoring()
        }
        .simultaneousGesture(
            // 🔥 同一方向滑动5次切换黑屏/亮屏
            DragGesture(minimumDistance: 50)
                .onEnded { value in
                    let now = Date()
                    
                    // 判断滑动方向
                    let horizontal = value.translation.width
                    let vertical = value.translation.height
                    let direction: String
                    if abs(horizontal) > abs(vertical) {
                        direction = horizontal > 0 ? "right" : "left"
                    } else {
                        direction = vertical > 0 ? "down" : "up"
                    }
                    
                    // 超过2秒 或 方向不同 → 重置计数
                    if now.timeIntervalSince(lastSwipeTime) > 2.0 || direction != lastSwipeDirection {
                        swipeCount = 0
                    }
                    
                    lastSwipeTime = now
                    lastSwipeDirection = direction
                    swipeCount += 1
                    
                    // 🔥 熄屏5次，亮屏20次（防止误触亮屏）
                    let threshold = isBlackout ? 20 : 5
                    if swipeCount >= threshold {
                        swipeCount = 0
                        lastSwipeDirection = ""
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isBlackout.toggle()
                            if isBlackout { showControls = false }
                        }
                        if isBlackout {
                            savedBrightness = UIScreen.main.brightness
                            UIScreen.main.brightness = 0.05
                        } else {
                            restoreFromBlackout()
                        }
                    }
                }
        )
        .fullScreenCover(isPresented: $showingProfile, onDismiss: {
            // 从个人中心返回推流页，恢复竖屏锁定
            AppDelegate.orientationLock = .portrait
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }) {
            ProfileView()
                .environmentObject(appState)
                .onAppear {
                    // ✅ 打开个人中心时，允许竖屏
                    AppDelegate.orientationLock = .all
                    UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
                    UIViewController.attemptRotationToDeviceOrientation()
                }
        }
        // 🔥 试用结束 - 停止推流，弹框提示（不退出应用）
        .onChange(of: showTrialEndAlert, perform: { newValue in
            if newValue {
                // 停止推流和断开WebSocket
                if rtc.isPublishing { print("⚠️ [原因] 绑定成功弹窗显示"); rtc.stopPublish() }
                WebSocketManager.shared.disconnect()

                // 🔥 不再退出应用，只是弹框提示
                // 用户可以选择激活或返回
            }
        })
        // 🔥 试用结束弹框
        .alert("试用已结束", isPresented: $showTrialEndAlert) {
            Button("去扫码绑定") {
                showTrialEndAlert = false
                // 跳转到扫码绑定页面
                appState.navigateToQRScanner()
            }
            Button("取消", role: .cancel) {
                showTrialEndAlert = false
                // ⭐ 跳到登录页让用户重新登录 (清 token 防止旧账号 auto-skip)
                UserDefaults.standard.set("", forKey: "jwt_token")
                UserDefaults.standard.set("", forKey: "permanent_token")
                appState.navigateToMonitorLogin()
            }
        } message: {
            Text(trialEndMessage.isEmpty ? "试用已结束，请扫码绑定设备后继续使用" : trialEndMessage)
        }
        // ⭐ §71 被另一台手机顶下线（确认后清 token 回登录页，对齐试用到期取消路径）
        .alert("已在其他设备登录", isPresented: $showKickedAlert) {
            Button("确定") {
                showKickedAlert = false
                UserDefaults.standard.set("", forKey: "jwt_token")
                UserDefaults.standard.set("", forKey: "permanent_token")
                AppDelegate.orientationLock = .portrait
                UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
                UIViewController.attemptRotationToDeviceOrientation()
                appState.navigateToMonitorLogin()
            }
        } message: {
            Text(kickedMessage.isEmpty ? "该账号已在其他设备登录，当前设备已下线" : kickedMessage)
        }
        // ⭐ 需求#13：版本更新软提示（不拦截推流，知道了即关）
        .alert("发现新版本", isPresented: $showUpdatePrompt) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(updatePromptText)
        }
        // ⭐ §56.11：留言未读回复弹框（点「已读」→ 后端置已读，之后登录不再弹；「稍后」= 下次登录还会弹）
        .alert("客服回复了你的留言", isPresented: $showUnreadRepliesAlert) {
            Button("已读，不再提醒") {
                let uid = UserDefaults.standard.integer(forKey: "user_id")
                if uid > 0 {
                    Task { try? await APIService.shared.markRepliesRead(userId: uid) }
                }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text(unreadRepliesText)
        }
        // ⭐ §59：登录广告弹框（WKWebView 加载后端广告页；「已读」本地记 version 该版本不再弹，「关闭」/下滑 = 下次登录还弹）
        .sheet(isPresented: $showLoginAdSheet) {
            LoginAdView(
                title: loginAdTitle,
                onRead: {
                    UserDefaults.standard.set(loginAdVersion, forKey: "login_ad_read_version")
                    showLoginAdSheet = false
                },
                onClose: {
                    showLoginAdSheet = false
                }
            )
        }
        // 激活页面
        .sheet(isPresented: $showingActivation, onDismiss: {
            AppDelegate.orientationLock = .portrait
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }) {
            ActivationView(onActivationSuccess: {
                print("✅ 激活成功，返回登录界面")
                lastShownStageEnded = 0
                hasAutoPublished = false
                
                // 推流已经停止了，WebSocket也已经断开了
                // 清理token，导航回登录页
                UserDefaults.standard.set("", forKey: "jwt_token")
                UserDefaults.standard.set("", forKey: "permanent_token")
                
                // 🔥 恢复竖屏（登录页面是竖屏）
                AppDelegate.orientationLock = .portrait
                UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
                UIViewController.attemptRotationToDeviceOrientation()
                
                // 导航回登录页
                appState.navigateToMonitorLogin()
            })
        }
        // ✅ 监听 App 生命周期（iOS 15+ 兼容写法）
        .onChange(of: scenePhase, perform: { newPhase in
            handleScenePhaseChange(to: newPhase)
        })
    }
    
    // MARK: - 事件驱动自动推流
    private func setupAutoPublishing() {
        // 监听摄像头预览就绪
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .cameraPreviewReady,
            object: nil,
            queue: .main
        ) { _ in
            self.isCameraReady = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.tryAutoPublish()
            }
        })
        
        // 监听推流失败通知
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .publishFailed,
            object: nil,
            queue: .main
        ) { notification in
            self.isAutoPublishInProgress = false
            
            if let reason = notification.userInfo?["reason"] as? String {
                print("❌ 推流失败: \(reason)")
                
                if self.autoPublishRetryCount < 1 {
                    self.autoPublishRetryCount += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                        if self.rtc.isPublishing {
                            print("⚠️ [原因] 自动推流失败重试")
                            self.rtc.stopPublish()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                self.hasAutoPublished = false
                                self.rtc.startPublish()
                            }
                        } else {
                            self.hasAutoPublished = false
                            self.rtc.startPublish()
                        }
                    }
                }
            }
        })
        
        // 监听WebSocket连接状态
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .webSocketConnectionStateChanged,
            object: nil,
            queue: .main
        ) { notification in
            if let userInfo = notification.userInfo,
               let stateRaw = userInfo["connectionState"] as? String,
               stateRaw == "connected" {
                self.isWebSocketConnected = true
                self.tryAutoPublish()
            } else {
                self.isWebSocketConnected = false
            }
        })
        
        // 监听重置推流请求
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .resetPublishRequested,
            object: nil,
            queue: .main
        ) { _ in
            print("🔄 收到重置推流请求")
            if self.rtc.isPublishing {
                print("⚠️ [原因] 服务器下发重置推流")
                self.rtc.stopPublish()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.rtc.startPublish()
                }
            } else {
                self.rtc.startPublish()
            }
        })
        
        // 监听睡眠/唤醒请求
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .cameraSleepRequested,
            object: nil,
            queue: .main
        ) { notification in
            let action = notification.userInfo?["action"] as? String ?? ""
            
            if action == "sleep" {
                if !self.rtc.isCameraSleeping {
                    print("💤 收到休眠指令")
                    self.rtc.sleepCamera()
                }
            } else if action == "wake" {
                let trialRequired = UserDefaults.standard.bool(forKey: "trial_required")
                let trialEnded = UserDefaults.standard.bool(forKey: "trial_ended")
                let activated = UserDefaults.standard.bool(forKey: "activated")
                
                if trialRequired && !activated && trialEnded {
                    WebSocketManager.shared.disconnect()
                    if self.lastShownStageEnded < 6 {
                        self.lastShownStageEnded = 6
                        self.trialEndMessage = "试用已结束，请扫码绑定设备后继续使用"
                        self.isTrialEnded = true
                        self.showTrialEndAlert = true
                    }
                    return
                }
                
                if self.rtc.isCameraSleeping {
                    print("☀️ 收到唤醒指令")
                self.rtc.wakeCamera()
            }
        }
        })
        
        // ⭐ §71 被另一台手机顶下线
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .kickedByNewDevice,
            object: nil,
            queue: .main
        ) { notification in
            if self.rtc.isPublishing { print("⚠️ [原因] 被其他设备顶下线"); self.rtc.stopPublish() }
            WebSocketManager.shared.disconnect()
            self.kickedMessage = (notification.userInfo?["message"] as? String) ?? "该账号已在其他设备登录，当前设备已下线"
            self.showKickedAlert = true
        })

        // 总后台 / PC「退出程序」：停推流、断开，进程由 WebSocketManager 随后结束
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .exitAppRequested,
            object: nil,
            queue: .main
        ) { _ in
            if self.rtc.isPublishing { print("⚠️ [原因] 收到退出程序指令"); self.rtc.stopPublish() }
            WebSocketManager.shared.disconnect()
        })

        // 监听试用断开请求
        noteTokens.add(NotificationCenter.default.addObserver(
            forName: .tryDisconnectRequested,
            object: nil,
            queue: .main
        ) { notification in
            let shouldDisconnect = notification.userInfo?["shouldDisconnect"] as? Bool ?? false
            let trialEnded = notification.userInfo?["trialEnded"] as? Bool ?? false
            let stageJustEnded = notification.userInfo?["stageJustEnded"] as? Int ?? 0
            let message = notification.userInfo?["message"] as? String ?? "试用时间已到"
            
            if shouldDisconnect {
                if self.rtc.isPublishing { print("⚠️ [原因] 网络类型切换断开"); self.rtc.stopPublish() }
                WebSocketManager.shared.disconnect()
                
                let shouldShowAlert = (stageJustEnded > 0 && stageJustEnded > self.lastShownStageEnded) || 
                                      (trialEnded && self.lastShownStageEnded < 6)
                
                if shouldShowAlert {
                    self.lastShownStageEnded = stageJustEnded > 0 ? stageJustEnded : 6
                    self.trialEndMessage = message.isEmpty ? "试用已结束，请扫码绑定设备后继续使用" : message
                    self.isTrialEnded = trialEnded
                    self.showTrialEndAlert = true
                    print("⏱️ 试用结束，弹框引导扫码绑定")
                }
            }
        })
    }
    
    private func tryAutoPublish() {
        // 检查试用状态
        let trialRequired = UserDefaults.standard.bool(forKey: "trial_required")
        let trialEnded = UserDefaults.standard.bool(forKey: "trial_ended")
        let activated = UserDefaults.standard.bool(forKey: "activated")
        
        if trialRequired && !activated && trialEnded {
            WebSocketManager.shared.disconnect()
            if lastShownStageEnded < 6 {
                lastShownStageEnded = 6
                trialEndMessage = "试用已结束，请扫码绑定设备后继续使用"
                isTrialEnded = true
                showTrialEndAlert = true
            }
            return
        }
        
        // 如果摄像头处于休眠状态，跳过
        if rtc.isCameraSleeping { return }
        
        // 防抖
        if isAutoPublishInProgress { return }
        
        // ✅ 检查 baseStreamKey 是否准备好（streamKey 会在 startPublish 时动态生成）
        guard !rtc.baseStreamKey.isEmpty else {
            print("⏳ baseStreamKey 未加载，0.5秒后重试...")
            // 延迟重试
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.tryAutoPublish()
            }
            return
        }
        
        // ✅ 所有条件都满足 + 未推流 + 未自动推流过，则自动开始推流
        guard isCameraReady,
              isWebSocketConnected,
              !rtc.isPublishing,
              !hasAutoPublished else {
            return
        }
        
        isAutoPublishInProgress = true
        print("✅ 开始自动推流")
        rtc.startPublish()
        
        // 延迟检查推流状态
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if self.rtc.isPublishing {
                self.hasAutoPublished = true
                self.isAutoPublishInProgress = false
                print("✅ 推流成功")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.isAutoPublishInProgress = false
                    if self.rtc.isPublishing {
                        self.hasAutoPublished = true
                    }
                }
            }
        }
    }
    
    // MARK: - App 生命周期处理
    private func handleScenePhaseChange(to newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            handleAppEnterBackground()
        case .inactive:
            break
        case .active:
            handleAppBecomeActive()
        @unknown default:
            break
        }
    }
    
    private func handleAppEnterBackground() {
        if rtc.isCameraSleeping { return }
        print("🔊 [保活] App进入后台，保持推流 (isPublishing=\(rtc.isPublishing))")
    }
    
    private func handleAppBecomeActive() {
        if rtc.isCameraSleeping { return }
        rtc.localView.backgroundColor = .black
        rtc.localView.isOpaque = true
        rtc.localView.contentMode = .scaleAspectFill

        hasAutoPublished = false
        autoPublishRetryCount = 0
        
        if let permanentToken = UserDefaults.standard.string(forKey: "permanent_token"), !permanentToken.isEmpty {
            rtc.updateStreamKey(permanentToken)
        }
        
        if !WebSocketManager.shared.isConnected {
            if let deviceId = UserDefaults.standard.string(forKey: "device_id") {
                WebSocketManager.shared.connect(deviceId: deviceId)
                isWebSocketConnected = false
            }
        } else {
            isWebSocketConnected = true
        }
        
        if rtc.capturer != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                rtc.reapplyConfigForWake()
            }
        } else {
            isCameraReady = false
        }

        // ⭐ §53.13：回前台后做一次推流健康检查。
        //   后台期间相机被系统收走、socket 死、ICE 断，但 isPublishing 还是 true →
        //   tryAutoPublish 的 `!isPublishing` 不成立不会重推，PC 那边也早就放弃重发 REQUEST，
        //   于是**谁都不再发起恢复，PC 上永远停在最后一帧**。这一步是唯一的恢复出口。
        //   延迟 1.2s：等 WS 重连与相机中断恢复先跑一拍，避免在半就绪状态上误判。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            rtc.publishHealthCheck("回前台")
        }
    }
}

// MARK: - 采集颜色滑块（PC 下发同步显示；本地拖动不回传 PC）
struct CaptureColorSliderView: View {
    let title: String
    @Binding var value: Float
    let remoteSyncToken: UInt
    let onLocalCommit: () -> Void

    @State private var localValue: Float = 0
    @State private var isDragging = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.white)
                .frame(width: 40, alignment: .leading)
            Slider(
                value: $localValue,
                in: -1...1,
                step: 0.05,
                onEditingChanged: { editing in
                    isDragging = editing
                    if !editing {
                        value = localValue
                        onLocalCommit()
                    }
                }
            )
            .accentColor(.white)
            Text(String(format: "%.2f", localValue))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(.white)
                .frame(width: 38)
        }
        .onAppear {
            localValue = value
        }
        .onChange(of: value) { newValue in
            if !isDragging {
                localValue = newValue
            }
        }
        .onChange(of: remoteSyncToken) { _ in
            if !isDragging {
                localValue = value
            }
        }
    }
}

// SwiftUI预览
#Preview {
    ContentView()
}
