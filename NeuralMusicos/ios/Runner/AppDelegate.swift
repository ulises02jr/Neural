import Flutter
import UIKit
import AVFoundation
import WebKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let audio = MultiTrackAudio()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let messenger = engineBridge.pluginRegistry
      .registrar(forPlugin: "NeuralChannels")?.messenger() else { return }
    _registrarCanales(messenger)
  }

  private func _registrarCanales(_ messenger: FlutterBinaryMessenger) {
    // Canal de audio del Modo Ensayo.
    let audioCh = FlutterMethodChannel(name: "neural/audio", binaryMessenger: messenger)
    audioCh.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "load":
        let stems = args["stems"] as? [[String: Any]] ?? []
        self.audio.load(stems) { r in
          switch r {
          case .success(let dur): result(dur)
          case .failure(let e): result(FlutterError(code: "load", message: e.localizedDescription, details: nil))
          }
        }
      case "play": self.audio.play(from: args["offset"] as? Double ?? 0); result(nil)
      case "pause": self.audio.pause(); result(nil)
      case "seek": self.audio.seek(to: args["offset"] as? Double ?? 0); result(nil)
      case "setVolume":
        if let id = args["id"] as? String, let v = args["value"] as? Double { self.audio.setVolume(id, Float(v)) }
        result(nil)
      case "setPitch":
        self.audio.setPitch(Float(args["semitones"] as? Double ?? 0))
        result(nil)
      case "position": result(self.audio.positionSec())
      case "isPlaying": result(self.audio.isPlaying)
      case "stop": self.audio.stop(); result(nil)
      case "cacheSize": result(self.audio.cacheBytes())
      case "clearCache": self.audio.clearCache(); result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }

    // Canal general: abrir URL, en vivo (WebView) y preferencias.
    let appCh = FlutterMethodChannel(name: "neural/app", binaryMessenger: messenger)
    appCh.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "openUrl":
        if let u = args["url"] as? String, let url = URL(string: u) { UIApplication.shared.open(url) }
        result(nil)
      case "openLive":
        if let u = args["url"] as? String, let url = URL(string: u) { AppDelegate._mostrarLive(url) }
        result(nil)
      case "prefsGet":
        result((try? String(contentsOf: AppDelegate.prefsFile, encoding: .utf8)) ?? "{}")
      case "prefsSet":
        if let s = args["json"] as? String {
          try? s.write(to: AppDelegate.prefsFile, atomically: true, encoding: .utf8)
        }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  static var prefsFile: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base.appendingPathComponent("neural_prefs.json")
  }

  // Muestra el sistema en vivo (LAN) en un WebView modal DENTRO de la app.
  private static func _mostrarLive(_ url: URL) {
    guard let top = _topVC() else { return }
    let vc = LiveWebVC(url: url)
    let nav = UINavigationController(rootViewController: vc)
    nav.modalPresentationStyle = .fullScreen
    top.present(nav, animated: true)
  }

  private static func _topVC() -> UIViewController? {
    let scene = UIApplication.shared.connectedScenes.first { $0.activationState == .foregroundActive } as? UIWindowScene
    var vc = scene?.keyWindow?.rootViewController
    while let p = vc?.presentedViewController { vc = p }
    return vc
  }
}

/// Pantalla WebView para el sistema en vivo por LAN.
class LiveWebVC: UIViewController {
  private let url: URL
  init(url: URL) { self.url = url; super.init(nibName: nil, bundle: nil) }
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "En vivo"
    view.backgroundColor = .black
    let wv = WKWebView(frame: view.bounds)
    wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(wv)
    wv.load(URLRequest(url: url))
    navigationItem.leftBarButtonItem =
      UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(cerrar))
  }
  @objc private func cerrar() { dismiss(animated: true) }
}

/// Motor de audio multipista (AVAudioEngine). Igual que en macOS.
class MultiTrackAudio {
  private let engine = AVAudioEngine()
  private var players: [String: AVAudioPlayerNode] = [:]
  private var files: [String: AVAudioFile] = [:]
  private var volumes: [String: Float] = [:]
  // Transposición en vivo con DOS pitch nodes COMPARTIDOS (no uno por stem): las pistas
  // transponibles se mezclan en busTrans → pitchTrans; las fijas en busFixed → pitchFixed (en 0).
  // En cada salto solo se ceban 2 nodos (antes 13+), por eso el salto transpuesto ya no tarda.
  private var busTrans = AVAudioMixerNode()        // mezcla de stems transponibles
  private var busFixed = AVAudioMixerNode()        // mezcla de stems fijos
  private var pitchTrans = AVAudioUnitTimePitch()  // transpone el bus transponible
  private var pitchFixed = AVAudioUnitTimePitch()  // queda en 0 (solo para igualar latencia/sync)
  private var busConectados = false                // buses ya cableados al engine
  private var fixedIds: Set<String> = []     // stems que NO se transponen (Click/Guía/Batería/Percusión/Loops)
  private var curSemitones: Float = 0        // transposición actual (semitonos)
  private var durationSec: Double = 0
  private var playing = false
  private var startOffsetSec: Double = 0
  private var startDate: Date? = nil

  private func activarSesion() {
    // En iOS hay que activar la sesion de audio para reproducir.
    let s = AVAudioSession.sharedInstance()
    try? s.setCategory(.playback, mode: .default)
    try? s.setActive(true)
  }

  func load(_ stems: [[String: Any]], completion: @escaping (Result<Double, Error>) -> Void) {
    stop()
    engine.stop()
    for (_, p) in players { engine.detach(p) }
    if busConectados {
      engine.detach(busTrans); engine.detach(busFixed)
      engine.detach(pitchTrans); engine.detach(pitchFixed)
      busConectados = false
    }
    players.removeAll(); files.removeAll(); volumes.removeAll()
    fixedIds.removeAll()
    durationSec = 0
    activarSesion()

    let dir = cacheDir
    let group = DispatchGroup()
    var firstError: Error? = nil
    let lock = NSLock()

    func usar(_ id: String, _ fileURL: URL) throws {
      let file = try AVAudioFile(forReading: fileURL)
      lock.lock()
      self.files[id] = file
      self.volumes[id] = 1.0
      let dur = Double(file.length) / file.processingFormat.sampleRate
      if dur > self.durationSec { self.durationSec = dur }
      lock.unlock()
    }

    for stem in stems {
      guard let id = stem["id"] as? String, let urlStr = stem["url"] as? String,
            let url = URL(string: urlStr) else { continue }
      let key = (stem["key"] as? String) ?? id
      if (stem["fixed"] as? Bool) ?? false { fixedIds.insert(id) }   // NO se transpone
      let dest = dir.appendingPathComponent(key)
      if FileManager.default.fileExists(atPath: dest.path) {
        do { try usar(id, dest) } catch { lock.lock(); firstError = firstError ?? error; lock.unlock() }
        continue
      }
      group.enter()
      URLSession.shared.dataTask(with: url) { data, _, err in
        defer { group.leave() }
        if let err = err { lock.lock(); firstError = firstError ?? err; lock.unlock(); return }
        guard let data = data else { return }
        do { try data.write(to: dest); try usar(id, dest) }
        catch {
          try? FileManager.default.removeItem(at: dest)
          lock.lock(); firstError = firstError ?? error; lock.unlock()
        }
      }.resume()
    }

    group.notify(queue: .main) {
      if self.files.isEmpty { completion(.failure(firstError ?? NSError(domain: "audio", code: -1))); return }
      // Dos buses compartidos, frescos en cada carga. Formato comun = SR de las pistas, estéreo.
      let sr = self.files.values.first?.processingFormat.sampleRate ?? 48000
      let mfmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
      self.busTrans = AVAudioMixerNode(); self.busFixed = AVAudioMixerNode()
      self.pitchTrans = AVAudioUnitTimePitch(); self.pitchFixed = AVAudioUnitTimePitch()
      self.pitchTrans.pitch = self.curSemitones * 100.0   // cents (semitono = 100)
      self.pitchFixed.pitch = 0.0                         // las fijas nunca se transponen
      self.pitchTrans.bypass = (self.curSemitones == 0)   // en original: bypass → arranque instantaneo
      self.pitchFixed.bypass = (self.curSemitones == 0)
      for n in [self.busTrans, self.busFixed] { self.engine.attach(n) }
      for n in [self.pitchTrans, self.pitchFixed] { self.engine.attach(n) }
      self.engine.connect(self.busTrans, to: self.pitchTrans, format: mfmt)
      self.engine.connect(self.pitchTrans, to: self.engine.mainMixerNode, format: mfmt)
      self.engine.connect(self.busFixed, to: self.pitchFixed, format: mfmt)
      self.engine.connect(self.pitchFixed, to: self.engine.mainMixerNode, format: mfmt)
      self.busConectados = true
      // Cada player entra a SU bus (transponible o fijo). El volumen/mute se queda en el player.
      var idxT = 0, idxF = 0
      for (id, file) in self.files {
        let player = AVAudioPlayerNode()
        self.engine.attach(player)
        if self.fixedIds.contains(id) {
          self.engine.connect(player, to: self.busFixed, fromBus: 0, toBus: idxF, format: file.processingFormat); idxF += 1
        } else {
          self.engine.connect(player, to: self.busTrans, fromBus: 0, toBus: idxT, format: file.processingFormat); idxT += 1
        }
        player.volume = self.volumes[id] ?? 1.0
        self.players[id] = player
      }
      self.engine.prepare()
      do { try self.engine.start(); completion(.success(self.durationSec)) }
      catch { completion(.failure(error)) }
    }
  }

  private func scheduleAll(from offsetSec: Double) {
    for (id, file) in files {
      guard let player = players[id] else { continue }
      player.stop()
      let sr = file.processingFormat.sampleRate
      let startFrame = AVAudioFramePosition(max(0, offsetSec) * sr)
      let total = file.length
      if startFrame >= total { continue }
      let count = AVAudioFrameCount(total - startFrame)
      player.scheduleSegment(file, startingFrame: startFrame, frameCount: count, at: nil, completionHandler: nil)
    }
  }

  func play(from offsetSec: Double, lead: Double = 0.20) {
    if !engine.isRunning { activarSesion(); engine.prepare(); try? engine.start() }
    scheduleAll(from: offsetSec)
    // Pre-rollear cada pista: deja los buffers listos para que TODAS arranquen exactamente
    // en el mismo instante. Sin esto, cada nodo se "calienta" al iniciar y entran desfasadas.
    for (_, player) in players { player.prepare(withFrameCount: 8192) }
    // Margen de anticipacion comun. Grande al arrancar (sincroniza todas las pistas);
    // corto en los re-seeks (saltos de arreglo) para no dejar hueco audible.
    // Anclar el arranque al RELOJ DE MUESTRAS del motor (no al reloj del sistema).
    // Todas las pistas comparten el mismo render clock del engine; darles el mismo
    // sampleTime futuro las hace arrancar EXACTAMENTE en el mismo frame, sin desfase.
    let outSR = engine.outputNode.outputFormat(forBus: 0).sampleRate
    let startAt: AVAudioTime
    if let rt = engine.outputNode.lastRenderTime, rt.isSampleTimeValid, outSR > 0 {
      let startSample = rt.sampleTime + AVAudioFramePosition(lead * outSR)
      startAt = AVAudioTime(sampleTime: startSample, atRate: outSR)
    } else {
      // Respaldo: si el motor aun no reporta tiempo de muestras, usar el reloj del sistema.
      startAt = AVAudioTime(hostTime: mach_absolute_time() &+ Self.hostTicks(lead))
    }
    for (_, player) in players { player.play(at: startAt) }
    playing = true
    startOffsetSec = max(0, offsetSec)
    startDate = Date().addingTimeInterval(lead)
  }

  private static func hostTicks(_ seconds: Double) -> UInt64 {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    let nanos = seconds * 1_000_000_000.0
    return UInt64(nanos * Double(info.denom) / Double(info.numer))
  }

  func pause() {
    guard playing else { return }
    startOffsetSec = positionSec()
    for (_, p) in players { p.pause() }
    playing = false
    startDate = nil
  }

  // Fundido del mixer (anti-click en los saltos). Rampa suave por pasos en el hilo principal.
  private var fadeTimer: Timer?
  private func rampMixer(to target: Float, over dur: Double, then: (() -> Void)? = nil) {
    fadeTimer?.invalidate()
    let mixer = engine.mainMixerNode
    let start = mixer.outputVolume
    let steps = max(1, Int(dur / 0.003))          // pasos de ~3 ms
    var i = 0
    fadeTimer = Timer.scheduledTimer(withTimeInterval: dur / Double(steps), repeats: true) { t in
      i += 1
      let f = Float(i) / Float(steps)
      mixer.outputVolume = start + (target - start) * f
      if i >= steps { t.invalidate(); mixer.outputVolume = target; then?() }
    }
  }

  private var seekGen = 0
  func seek(to offsetSec: Double) {
    let wasPlaying = playing
    let target = max(0, min(offsetSec, durationSec))
    seekGen += 1
    let gen = seekGen
    if wasPlaying {
      // Anti-click: fundido de salida corto → saltar → fundido de entrada corto.
      rampMixer(to: 0.0, over: 0.015) { [weak self] in
        guard let self = self, gen == self.seekGen else { return }
        for (_, p) in self.players { p.stop() }
        self.startOffsetSec = target
        self.play(from: target, lead: 0.04)       // lead corto: sin hueco audible en el salto
        self.rampMixer(to: 1.0, over: 0.022)
      }
    } else {
      for (_, p) in players { p.stop() }
      startOffsetSec = target
      startDate = nil
    }
  }

  func stop() {
    for (_, p) in players { p.stop() }
    playing = false
    startOffsetSec = 0
    startDate = nil
  }

  func setVolume(_ id: String, _ value: Float) {
    volumes[id] = value
    players[id]?.volume = value
  }

  /// Transposición en vivo: cambia el tono de los stems transponibles (sin tocar los fijos).
  func setPitch(_ semitones: Float) {
    curSemitones = semitones
    // En tono ORIGINAL (0 semitonos) ambos nodos van en bypass: el audio pasa de largo sin
    // procesarse → entra al instante. Al transponer se activan los DOS parejo (el fijo en 0,
    // solo para igualar latencia) para que las fijas y las transponibles no se desincronicen.
    let bypass = (semitones == 0)
    pitchTrans.pitch = semitones * 100.0   // cents (semitono = 100)
    pitchTrans.bypass = bypass
    pitchFixed.pitch = 0.0
    pitchFixed.bypass = bypass
  }

  func positionSec() -> Double {
    // Posicion medida del AUDIO REAL (no del reloj): cuenta los frames que el motor
    // de verdad reprodujo. Asi la aguja ESPERA a que entre el sonido (sea 0.2 s en
    // tono original u 8 s con transposicion por el cebado del pitch) y nunca se adelanta;
    // el auto-avance de secciones tampoco salta antes de tiempo, asi no se acumula el desfase.
    // Guardas estrictas: solo consultar playerTime cuando TODO esta en estado valido.
    // (Consultarlo en un estado transitorio —motor parado, nodo no reproduciendo— puede
    //  lanzar una excepcion nativa y CERRAR la app; pasa mas seguido con arreglos por los
    //  multiples seeks. Si algo no esta listo, devolvemos el inicio del tramo sin tocar nada.)
    if playing, engine.isRunning,
       let p = players.values.first, p.isPlaying,
       let nodeTime = p.lastRenderTime, nodeTime.isSampleTimeValid,
       let pt = p.playerTime(forNodeTime: nodeTime),
       pt.isSampleTimeValid, pt.sampleRate > 0 {
      // sampleTime es NEGATIVO durante el 'lead' (antes del arranque real), 0 al empezar
      // el audio, y luego cuenta los frames reproducidos. max(0,...) mantiene la aguja
      // quieta en el inicio del tramo hasta que entra el sonido.
      let reproducido = max(0, Double(pt.sampleTime) / pt.sampleRate)
      return min(startOffsetSec + reproducido, durationSec)
    }
    // Aun sin reloj de muestras valido: quedarse en el inicio del tramo (no adelantar).
    return startOffsetSec
  }

  var isPlaying: Bool { playing }

  private var cacheDir: URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let dir = base.appendingPathComponent("ensayo_cache", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  func cacheBytes() -> Int {
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
    var total = 0
    for u in items { if let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { total += sz } }
    return total
  }

  func clearCache() {
    stop()
    let fm = FileManager.default
    if let items = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
      for u in items { try? fm.removeItem(at: u) }
    }
  }
}
