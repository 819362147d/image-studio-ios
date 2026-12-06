import SwiftUI
import Photos

enum Backend: String, CaseIterable, Identifiable {
    case cloud = "云端·全球"
    case forge = "Forge / WebUI"
    case comfy = "ComfyUI"
    var id: String { rawValue }
}

struct GenParams {
    var prompt: String
    var negative: String
    var model: String
    var width: Int
    var height: Int
    var steps: Int
    var cfg: Double
    var seed: Int
    var cloudModel: String = "flux"
}

enum StudioError: LocalizedError {
    case badURL, http(Int), server(String), decode, timeout
    var errorDescription: String? {
        switch self {
        case .badURL: return "服务器地址不对"
        case .http(let c): return "服务器返回 HTTP \(c)"
        case .server(let m): return m
        case .decode: return "服务器返回的数据解析失败"
        case .timeout: return "等服务器出图超时（120 次轮询）"
        }
    }
}

@MainActor
final class Studio: ObservableObject {
    @Published var backend: Backend = Backend(rawValue: UserDefaults.standard.string(forKey: "backend") ?? "") ?? .cloud {
        didSet { UserDefaults.standard.set(backend.rawValue, forKey: "backend") }
    }
    @Published var baseURL: String = UserDefaults.standard.string(forKey: "baseURL") ?? "http://192.168.1.10:7860" {
        didSet { UserDefaults.standard.set(baseURL, forKey: "baseURL") }
    }
    @Published var busy = false
    @Published var status = "未连接"
    @Published var result: UIImage? = nil
    @Published var history: [URL] = []

    static let presetModels = [
        "lustifySDXL.safetensors",
        "juggernautXL_ragnarok.safetensors",
        "realvisxlV50.safetensors",
        "ponyRealism.safetensors",
        "cyberrealisticPony.safetensors",
        "cyberillustrious.safetensors"
    ]

    init() { reloadHistory() }

    private func root() throws -> URL {
        let s = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        guard let u = URL(string: s) else { throw StudioError.badURL }
        return u
    }

    func testConnection() async {
        if backend == .cloud { status = "云端模式不需要服务器，直接去制图页生成 ✅"; return }
        busy = true; defer { busy = false }
        do {
            let base = try root()
            let path = backend == .forge ? "/sdapi/v1/sd-models" : "/system_stats"
            var req = URLRequest(url: base.appendingPathComponent(String(path.dropFirst())))
            req.timeoutInterval = 10
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            status = code == 200 ? "连接成功 ✅ \(backend.rawValue)" : "连接失败 HTTP \(code)"
        } catch { status = "连接失败：\(error.localizedDescription)" }
    }

    func generate(_ p: GenParams) async {
        busy = true; status = backend == .cloud ? "云端生成中…（一般 10–60 秒）" : "生成中…（SDXL 一般 20–60 秒）"; defer { busy = false }
        do {
            let img: UIImage
            switch backend {
            case .cloud: img = try await cloudGenerate(p)
            case .forge: img = try await forgeGenerate(p)
            case .comfy: img = try await comfyGenerate(p)
            }
            result = img
            saveToHistory(img)
            status = "完成 ✅ \(Int(img.size.width))×\(Int(img.size.height))"
        } catch { status = "失败：\(error.localizedDescription)" }
    }

    private func postJSON(_ url: URL, _ body: [String: Any], timeout: TimeInterval = 600) async throws -> [String: Any] {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = timeout
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw StudioError.server("HTTP \(code)：\(String(data: data, encoding: .utf8)?.prefix(200) ?? "")")
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw StudioError.decode }
        return obj
    }

    private func cloudGenerate(_ p: GenParams) async throws -> UIImage {
        var lastError: Error = StudioError.decode
        for model in [p.cloudModel, p.cloudModel == "flux" ? "turbo" : "flux"] {
            do { return try await pollinations(p, model: model) }
            catch { lastError = error }
        }
        throw lastError
    }

    private func pollinations(_ p: GenParams, model: String) async throws -> UIImage {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let enc = p.prompt.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let neg = p.negative.isEmpty ? "" : " Negative prompt: \(p.negative)"
        let encNeg = neg.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let urlStr = "https://image.pollinations.ai/prompt/\(enc)\(encNeg)?width=\(p.width)&height=\(p.height)&seed=\(p.seed)&model=\(model)&nologo=true"
        guard let url = URL(string: urlStr) else { throw StudioError.badURL }
        var req = URLRequest(url: url)
        req.timeoutInterval = 240
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw StudioError.http(code) }
        guard let img = UIImage(data: data) else { throw StudioError.decode }
        return img
    }

    private func forgeGenerate(_ p: GenParams) async throws -> UIImage {
        let base = try root()
        let body: [String: Any] = [
            "prompt": p.prompt, "negative_prompt": p.negative,
            "steps": p.steps, "cfg_scale": p.cfg,
            "width": p.width, "height": p.height,
            "seed": p.seed, "sampler_name": "Euler a",
            "batch_size": 1, "n_iter": 1,
            "override_settings": ["sd_model_checkpoint": p.model],
            "override_settings_restore_afterwards": true
        ]
        let obj = try await postJSON(base.appendingPathComponent("sdapi/v1/txt2img"), body)
        guard let images = obj["images"] as? [String], let first = images.first else { throw StudioError.decode }
        var b64 = first
        if let r = b64.range(of: "base64,") { b64 = String(b64[r.upperBound...]) }
        guard let data = Data(base64Encoded: b64), let img = UIImage(data: data) else { throw StudioError.decode }
        return img
    }

    private func comfyGenerate(_ p: GenParams) async throws -> UIImage {
        let base = try root()
        let workflow: [String: Any] = [
            "3": ["class_type": "KSampler", "inputs": [
                "seed": p.seed, "steps": p.steps, "cfg": p.cfg,
                "sampler_name": "euler", "scheduler": "normal", "denoise": 1.0,
                "model": ["4", 0], "positive": ["6", 0], "negative": ["7", 0], "latent_image": ["5", 0]]],
            "4": ["class_type": "CheckpointLoaderSimple", "inputs": ["ckpt_name": p.model]],
            "5": ["class_type": "EmptyLatentImage", "inputs": ["width": p.width, "height": p.height, "batch_size": 1]],
            "6": ["class_type": "CLIPTextEncode", "inputs": ["text": p.prompt, "clip": ["4", 1]]],
            "7": ["class_type": "CLIPTextEncode", "inputs": ["text": p.negative, "clip": ["4", 1]]],
            "8": ["class_type": "VAEDecode", "inputs": ["samples": ["3", 0], "vae": ["4", 2]]],
            "9": ["class_type": "SaveImage", "inputs": ["filename_prefix": "ImageStudio", "images": ["8", 0]]]
        ]
        let obj = try await postJSON(base.appendingPathComponent("prompt"),
                                     ["prompt": workflow, "client_id": UUID().uuidString], timeout: 60)
        guard let pid = obj["prompt_id"] as? String else { throw StudioError.decode }
        for _ in 0..<120 {
            try await Task.sleep(nanoseconds: 1_500_000_000)
            var req = URLRequest(url: base.appendingPathComponent("history/\(pid)"))
            req.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let hist = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entry = hist[pid] as? [String: Any],
                  let outputs = entry["outputs"] as? [String: Any],
                  let node = outputs["9"] as? [String: Any],
                  let images = node["images"] as? [[String: Any]],
                  let first = images.first,
                  let filename = first["filename"] as? String else { continue }
            let subfolder = first["subfolder"] as? String ?? ""
            let type = first["type"] as? String ?? "output"
            var comps = URLComponents(url: base.appendingPathComponent("view"), resolvingAgainstBaseURL: false)!
            comps.queryItems = [URLQueryItem(name: "filename", value: filename),
                                URLQueryItem(name: "subfolder", value: subfolder),
                                URLQueryItem(name: "type", value: type)]
            let (imgData, _) = try await URLSession.shared.data(from: comps.url!)
            guard let img = UIImage(data: imgData) else { throw StudioError.decode }
            return img
        }
        throw StudioError.timeout
    }

    // MARK: history on disk
    private var historyDir: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("history")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    func saveToHistory(_ img: UIImage) {
        let f = historyDir.appendingPathComponent("\(Int(Date().timeIntervalSince1970)).png")
        if let data = img.pngData() { try? data.write(to: f) }
        reloadHistory()
    }
    func reloadHistory() {
        let files = (try? FileManager.default.contentsOfDirectory(at: historyDir, includingPropertiesForKeys: nil)) ?? []
        history = files.filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func deleteHistory(_ url: URL) { try? FileManager.default.removeItem(at: url); reloadHistory() }
    func tempShareURL(_ img: UIImage) -> URL? {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("share.png")
        guard let data = img.pngData(), (try? data.write(to: f)) != nil else { return nil }
        return f
    }
}

struct ContentView: View {
    @StateObject private var studio = Studio()
    var body: some View {
        TabView {
            GenerateView().environmentObject(studio)
                .tabItem { Label("制图", systemImage: "photo.badge.plus") }
            HistoryView().environmentObject(studio)
                .tabItem { Label("历史", systemImage: "photo.stack") }
            SettingsView().environmentObject(studio)
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
    }
}

struct GenerateView: View {
    @EnvironmentObject var studio: Studio
    @State private var prompt = ""
    @State private var negative = "lowres, bad anatomy, bad hands, text, watermark, blurry"
    @State private var model = Studio.presetModels[0]
    @State private var cloudModel = "flux"
    @State private var sizeIdx = 1
    @State private var steps: Double = 25
    @State private var cfg: Double = 6
    @State private var savedNote = ""
    private let sizes: [(String, Int, Int)] = [
        ("方图 1024×1024", 1024, 1024),
        ("竖图 832×1216", 832, 1216),
        ("横图 1216×832", 1216, 832),
        ("小图 512×512", 512, 512)
    ]
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("提示词（英文效果最好）").font(.headline)
                    TextEditor(text: $prompt).frame(height: 90)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.gray.opacity(0.4)))
                    Text("负面提示词").font(.headline)
                    TextEditor(text: $negative).frame(height: 54)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.gray.opacity(0.4)))
                    if studio.backend == .cloud {
                        Text("云端模型（全球直连，免 Key 免服务器）").font(.headline)
                        Picker("云端模型", selection: $cloudModel) {
                            Text("flux（质量优先）").tag("flux")
                            Text("turbo（速度优先）").tag("turbo")
                        }.pickerStyle(.segmented)
                    } else {
                        Text("底模（点右侧换预设，也可直接改成你服务器上的文件名）").font(.headline)
                        HStack {
                            TextField("checkpoint 文件名", text: $model).textFieldStyle(.roundedBorder)
                            Menu {
                                ForEach(Studio.presetModels, id: \.self) { m in Button(m) { model = m } }
                            } label: { Image(systemName: "list.bullet") }
                        }
                    }
                    Picker("尺寸", selection: $sizeIdx) {
                        ForEach(sizes.indices, id: \.self) { Text(sizes[$0].0).tag($0) }
                    }.pickerStyle(.segmented)
                    if studio.backend != .cloud {
                        HStack { Text("步数 \(Int(steps))"); Slider(value: $steps, in: 5...60, step: 1) }
                        HStack { Text("CFG \(cfg, specifier: "%.1f")"); Slider(value: $cfg, in: 1...15, step: 0.5) }
                    }
                    Button {
                        let s = sizes[sizeIdx]
                        let p = GenParams(prompt: prompt, negative: negative, model: model,
                                          width: s.1, height: s.2, steps: Int(steps), cfg: cfg,
                                          seed: Int.random(in: 0...999_999_999), cloudModel: cloudModel)
                        Task { await studio.generate(p) }
                    } label: {
                        HStack { if studio.busy { ProgressView() }; Text(studio.busy ? "生成中…" : "生成图片") }
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).disabled(studio.busy || prompt.isEmpty)
                    Text(studio.status).font(.footnote).foregroundStyle(.secondary)
                    if let img = studio.result {
                        Image(uiImage: img).resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        HStack {
                            Button("存到相册") {
                                PHPhotoLibrary.shared().performChanges {
                                    PHAssetChangeRequest.creationRequestForAsset(from: img)
                                } completionHandler: { ok, _ in
                                    DispatchQueue.main.async { savedNote = ok ? "已存到相册 ✅" : "存相册失败，去系统设置给相册权限" }
                                }
                            }.buttonStyle(.bordered)
                            if let url = studio.tempShareURL(img) {
                                ShareLink(item: url) { Text("分享") }.buttonStyle(.bordered)
                            }
                        }
                        if !savedNote.isEmpty { Text(savedNote).font(.footnote) }
                    }
                    Spacer(minLength: 8)
                }.padding()
            }.navigationTitle("AI制图")
        }
    }
}

struct HistoryView: View {
    @EnvironmentObject var studio: Studio
    private let cols = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(studio.history, id: \.self) { url in
                        if let data = try? Data(contentsOf: url), let img = UIImage(data: data) {
                            Image(uiImage: img).resizable().scaledToFill()
                                .frame(height: 110).clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .contextMenu {
                                    Button(role: .destructive) { studio.deleteHistory(url) } label: { Text("删除") }
                                }
                        }
                    }
                }.padding(8)
                if studio.history.isEmpty { Text("还没有生成记录").foregroundStyle(.secondary).padding() }
            }.navigationTitle("历史")
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var studio: Studio
    var body: some View {
        NavigationStack {
            Form {
                Section("后端类型") {
                    Picker("后端", selection: $studio.backend) {
                        ForEach(Backend.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section("服务器地址") {
                    TextField("http://192.168.1.10:7860", text: $studio.baseURL)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    Text(studio.backend == .cloud
                         ? "云端·全球模式不需要服务器地址，装上就能在任何网络出图（Pollinations，免 Key）"
                         : studio.backend == .forge
                         ? "Forge / A1111 WebUI：启动时带 --api，默认端口 7860"
                         : "ComfyUI：默认端口 8188，地址填 http://主机:8188")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(studio.busy ? "测试中…" : "测试连接") { Task { await studio.testConnection() } }
                        .disabled(studio.busy)
                    Text(studio.status).font(.footnote)
                }
                Section("说明") {
                    Text("手机端只做遥控：出图在你的 GPU 服务器上跑（Forge Neo / ComfyUI + SDXL 系底模，如 Lustify、Juggernaut XL、RealVisXL、Pony 系）。手机和服务器要在同一局域网，或通过你自己的 VPN/内网穿透连通。底模文件名以服务器 models/checkpoints 里的实际文件为准。")
                        .font(.footnote)
                }
            }.navigationTitle("设置")
        }
    }
}
