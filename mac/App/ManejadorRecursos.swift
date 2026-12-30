import Foundation
import WebKit

/// Sirve el juego desde adentro del paquete de la app, bajo `aoforever://localhost/www/…`.
///
/// ES EL EQUIVALENTE iOS DEL WebViewAssetLoader DE ANDROID, y existe por el mismo motivo:
/// con `file://` el WKWebView usa un ORIGEN OPACO y se rompe medio cliente —
///   1) localStorage tira SecurityError → se caen options.ts, servers.ts, runtime.ts y main.ts,
///   2) fetch() sobre file:// está bloqueado → no cargan los .json de init/, los mapas ni version.txt,
///   3) Assets.load() de PixiJS usa fetch + createImageBitmap: mismo problema,
///   4) abrir un wss:// desde un origen opaco es terreno gris.
///
/// En Android eso se resuelve con un origen https REAL. En iOS ESO NO SE PUEDE: pasarle
/// http o https a `setURLSchemeHandler` lanza excepción, porque son esquemas que WKWebView
/// maneja nativamente. La salida es un esquema propio con host, que es exactamente lo que
/// hacen Capacitor y Cordova en decenas de miles de apps publicadas.
///
/// El precio de no ser un "secure context" es UNA sola cosa en todo el cliente:
/// `navigator.clipboard` (los botones "Copiar CBU"/"Copiar Alias" del Mercado). Se tapa
/// desde el lado nativo en parche_ios.js. No hay ningún otro uso de API que exija contexto
/// seguro: ni crypto.subtle, ni serviceWorker, ni getUserMedia, ni geolocation.
final class ManejadorRecursos: NSObject, WKURLSchemeHandler {

    /// Carpeta `www` dentro del paquete (la copia exacta de web/dist).
    private let raiz: URL

    /// Tareas vivas. WebKit puede cancelar una tarea mientras se lee el archivo, y
    /// responderle a una tarea ya cancelada hace CRASHEAR el proceso. Se accede siempre
    /// bajo el candado.
    private var vivas = Set<ObjectIdentifier>()
    private let candado = NSLock()

    /// Cola propia: leer 137 MB de recursos no puede bloquear el hilo principal.
    private let cola = DispatchQueue(label: "cc.aoforever.recursos", qos: .userInitiated, attributes: .concurrent)

    /// 30-12-2026: trae del hosting lo que esta version de la app no lleva adentro (skins, mapas y sonidos nuevos).
    private let bajador = BajadorRecursos()

    override init() {
        // resourceURL y NO bundleURL: en iOS son la misma carpeta, pero en la app de Mac
        // (Mac Catalyst) los recursos viven en AOForever.app/Contents/Resources/. Con
        // bundleURL la Mac buscaria www/ en la raiz del .app, no habria NADA y el juego
        // arrancaria en negro (todo 404).
        let base = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        raiz = base.appendingPathComponent("www", isDirectory: true)
        super.init()
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        candado.lock(); vivas.insert(id); candado.unlock()

        guard let url = task.request.url else {
            terminar(task, id, error: URLError(.badURL))
            return
        }

        // El path llega percent-encoded. El juego tiene nombres heredados del cliente VB6
        // con espacios, "+" y paréntesis ("recursos/graficos/+ 4 polar.png",
        // "recursos/wav/145 .wav", "recursos/graficos/1a (2).png"), así que decodificar
        // NO es opcional.
        var relativo = url.path
        if relativo.hasPrefix("/") { relativo.removeFirst() }
        relativo = relativo.removingPercentEncoding ?? relativo

        // "vivo/recursos/…" (30-12-2026, web/src/config/recursosVivos.ts): el juego quiere el del HOSTING y no el del paquete.
        let vivo = relativo.hasPrefix("vivo/")
        if vivo { relativo = String(relativo.dropFirst(5)) }

        // El index vive en www/index.html y las URLs son .../www/…: se saca ese prefijo
        // para no terminar buscando www/www/…
        if relativo.hasPrefix("www/") { relativo = String(relativo.dropFirst(4)) }
        if relativo.isEmpty { relativo = "index.html" }

        let archivo = raiz.appendingPathComponent(relativo)

        // Cinturón contra path traversal: nada fuera de www/, aunque la URL traiga "..".
        guard archivo.standardizedFileURL.path.hasPrefix(raiz.standardizedFileURL.path) else {
            responder404(task, id)
            return
        }

        let ruta = relativo
        let rango = task.request.value(forHTTPHeaderField: "Range")
        let agente = task.request.value(forHTTPHeaderField: "User-Agent")

        cola.async { [weak self] in
            guard let self else { return }
            if !vivo, let datos = try? Data(contentsOf: archivo, options: .mappedIfSafe) {
                self.responder(task, id, url, ruta, rango, datos)
                return
            }
            // No esta en el paquete: si es un recurso del juego se le pide al hosting.
            guard BajadorRecursos.leToca(ruta, vivo: vivo) else {
                self.responder404(task, id)
                return
            }
            self.bajador.traer(ruta, siempre: vivo, agente: agente) { [weak self] datos, noExiste in
                guard let self else { return }
                if let datos {
                    self.responder(task, id, url, ruta, rango, datos)
                } else {
                    self.responder404(task, id, elHostingTampoco: noExiste)
                }
            }
        }
    }

    /// Contesta con el archivo entero o, si lo piden, con un pedazo.
    private func responder(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, _ url: URL,
                           _ ruta: String, _ rango: String?, _ datos: Data) {
        let mime = Self.mime(de: ruta)

        // RANGO: el <audio> de la pantalla del Mercado (MusicaMercada.wav, ~1,8 MB)
        // pide con Range, y WebKit espera un 206 con Content-Range. Sin esto el audio
        // no arranca o se corta.
        if let rango, let (desde, hasta) = Self.parseRango(rango, total: datos.count) {
            let trozo = datos.subdata(in: desde..<(hasta + 1))
            let cab: [String: String] = [
                "Content-Type": mime,
                "Content-Length": String(trozo.count),
                "Content-Range": "bytes \(desde)-\(hasta)/\(datos.count)",
                "Accept-Ranges": "bytes",
                "Access-Control-Allow-Origin": "*",
            ]
            let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: cab)!
            entregar(task, id, resp, trozo)
            return
        }

        let cab: [String: String] = [
            "Content-Type": mime,
            "Content-Length": String(datos.count),
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
        ]
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: cab)!
        entregar(task, id, resp, datos)
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        candado.lock(); vivas.remove(id); candado.unlock()
    }

    // MARK: - Entrega segura

    private func sigueViva(_ id: ObjectIdentifier) -> Bool {
        candado.lock(); defer { candado.unlock() }
        return vivas.contains(id)
    }

    private func entregar(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, _ resp: URLResponse, _ datos: Data) {
        DispatchQueue.main.async {
            guard self.sigueViva(id) else { return }
            task.didReceive(resp)
            task.didReceive(datos)
            task.didFinish()
            self.candado.lock(); self.vivas.remove(id); self.candado.unlock()
        }
    }

    private func terminar(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, error: Error) {
        DispatchQueue.main.async {
            guard self.sigueViva(id) else { return }
            task.didFailWithError(error)
            self.candado.lock(); self.vivas.remove(id); self.candado.unlock()
        }
    }

    /// 404 con cuerpo VACÍO y `text/plain`.
    ///
    /// NUNCA `text/html`: main.ts y preloadAssets.ts descartan toda respuesta cuyo
    /// content-type contenga text/html — así detectan un "404 disfrazado" del hosting. Si
    /// acá se devolviera html, un archivo faltante se vería como un archivo corrupto.
    /// `elHostingTampoco`: ya se le pregunto y no lo tiene, para que el juego no vuelva a pedirselo por su cuenta.
    private func responder404(_ task: WKURLSchemeTask, _ id: ObjectIdentifier, elHostingTampoco: Bool = false) {
        guard let url = task.request.url else { return }
        var cab = ["Content-Type": "text/plain", "Content-Length": "0"]
        if elHostingTampoco { cab["X-AOF-No-Existe"] = "1" }
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: cab)!
        entregar(task, id, resp, Data())
    }

    // MARK: - MIME y Range

    /// MIME por EXTENSIÓN, nunca adivinado.
    ///
    /// Es la misma tabla que la clase ManejadorAssets de Android y por el mismo motivo: el
    /// juego está lleno de nombres raros heredados del VB6, y adivinar el tipo por el
    /// nombre falla. Para el bundle es fatal: el index emite `<script type="module">`, y
    /// con un MIME que no sea de JavaScript WebKit lo BLOQUEA → pantalla negra.
    static func mime(de ruta: String) -> String {
        switch (ruta as NSString).pathExtension.lowercased() {
        case "js", "mjs":  return "text/javascript"
        case "html", "htm": return "text/html"
        case "css":        return "text/css"
        case "json":       return "application/json"
        case "xml":        return "text/xml"
        case "png":        return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif":        return "image/gif"
        case "webp":       return "image/webp"
        case "wav":        return "audio/wav"
        case "mid", "midi": return "audio/midi"
        case "ttf":        return "font/ttf"
        case "otf":        return "font/otf"
        case "woff2":      return "font/woff2"
        // .map (mapas del juego) y .fnt se leen con arrayBuffer()/text(): el MIME no
        // influye. Lo único que importa es que NO sea text/html.
        default:           return "text/plain"
        }
    }

    /// "bytes=0-1023", "bytes=500-" o "bytes=-500". Devuelve el rango cerrado ya acotado.
    static func parseRango(_ header: String, total: Int) -> (Int, Int)? {
        guard total > 0, header.hasPrefix("bytes=") else { return nil }
        let cuerpo = header.dropFirst("bytes=".count)
        let partes = cuerpo.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard partes.count == 2 else { return nil }
        let a = String(partes[0]), b = String(partes[1])

        var desde: Int
        var hasta: Int
        if a.isEmpty {
            // Sufijo: los últimos N bytes.
            guard let n = Int(b), n > 0 else { return nil }
            desde = max(0, total - n)
            hasta = total - 1
        } else {
            guard let d = Int(a) else { return nil }
            desde = d
            hasta = b.isEmpty ? total - 1 : (Int(b) ?? total - 1)
        }
        guard desde >= 0, desde < total else { return nil }
        hasta = min(hasta, total - 1)
        guard hasta >= desde else { return nil }
        return (desde, hasta)
    }
}

/// 30-12-2026 — LO QUE ESTA VERSION DE LA APP NO TRAE SE BAJA DEL HOSTING Y QUEDA GUARDADO.
///
/// Los de Mac se quejaban de que no ven las skins nuevas: la app lleva los graficos adentro, asi que hasta que Apple aprueba la
/// version siguiente no conoce los de las tandas nuevas. Desde la 1.67 el juego se los pedia por su cuenta a aoforever.cc
/// (web/src/config/recursosVivos.ts), pero eso solo anda si el hosting manda el permiso de lectura para otro origen
/// (web/public/.htaccess), y nada quedaba guardado. Aca los baja la propia app: no necesita ese permiso, cada archivo se baja una
/// sola vez y, sin internet, se usa lo ultimo que se bajo. Sirve igual para iPhone, iPad y Mac.
///
/// Solo DATOS del juego (graficos, mapas, musica, sonidos e indices de recursos/): nunca paginas ni codigo.
final class BajadorRecursos {

    /// Los datos, o nil si no se pudo; `noExiste` = el hosting contesto que no lo tiene.
    typealias Listo = (_ datos: Data?, _ noExiste: Bool) -> Void

    /// Lo que se busca solo cuando falta en el paquete.
    private static let solas: Set<String> = ["png", "jpg", "jpeg", "map", "mid", "mp3"]
    /// Lo que se busca unicamente si el juego lo pide con "vivo/": los indices, y los sonidos (de esos prueba varios nombres con
    /// mayusculas y minusculas, y el "no esta" del paquete tiene que ser inmediato).
    private static let aPedido: Set<String> = ["json", "wav"]

    /// Cuanto vale lo guardado sin volver a preguntar si cambio.
    private static let vigencia: TimeInterval = 3 * 24 * 3600

    private let sitio: String
    private let carpeta: URL
    private let sesion: URLSession

    /// Una sola bajada por archivo a la vez: los demas pedidos esperan esa misma. Siempre bajo el candado.
    private var enCurso: [String: [Listo]] = [:]
    /// Lo que no se pudo traer y hasta cuando no se insiste (una lamina que falta la piden todos los personajes en pantalla).
    private var fallos: [String: (hasta: Date, noExiste: Bool)] = [:]
    private let candado = NSLock()

    init(sitio: String = "https://aoforever.cc/jugar/", guardarEn: URL? = nil, version: String? = nil) {
        self.sitio = sitio
        let base = guardarEn
            ?? (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory)
                .appendingPathComponent("recursosAOF", isDirectory: true)
        // Una carpeta por build: al actualizar la app se empieza de cero (lo nuevo ya viene en el paquete).
        let build = version ?? (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0")
        carpeta = base.appendingPathComponent(build, isDirectory: true)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 120
        cfg.httpMaximumConnectionsPerHost = 8
        sesion = URLSession(configuration: cfg)

        DispatchQueue.global(qos: .utility).async {
            let otras = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
            for vieja in otras where vieja.lastPathComponent != build { try? FileManager.default.removeItem(at: vieja) }
        }
    }

    /// ¿Es un recurso del juego que se puede ir a buscar?
    static func leToca(_ ruta: String, vivo: Bool) -> Bool {
        guard ruta.hasPrefix("recursos/"), !ruta.contains(".."), !ruta.contains("\\") else { return false }
        let ext = (ruta as NSString).pathExtension.lowercased()
        return solas.contains(ext) || (vivo && aPedido.contains(ext))
    }

    /// `siempre`: preguntarle al hosting aunque haya una copia reciente (si no cambio contesta "igual" y no se baja de nuevo).
    func traer(_ ruta: String, siempre: Bool, agente: String?, listo: @escaping Listo) {
        let copia = carpeta.appendingPathComponent(ruta)
        let ahora = Date()
        if !siempre, let fecha = Self.fecha(copia), abs(ahora.timeIntervalSince(fecha)) < Self.vigencia,
           let datos = Self.leer(copia) {
            listo(datos, false)
            return
        }

        candado.lock()
        if !siempre, let previo = fallos[ruta], previo.hasta > ahora {
            candado.unlock()
            listo(Self.leer(copia), previo.noExiste)
            return
        }
        if enCurso[ruta] != nil {
            enCurso[ruta]?.append(listo)
            candado.unlock()
            return
        }
        enCurso[ruta] = [listo]
        candado.unlock()

        // Los nombres traen espacios, "+" y parentesis, heredados del VB6.
        var letras = CharacterSet.urlPathAllowed
        letras.remove(charactersIn: "+;")
        guard let escapada = ruta.addingPercentEncoding(withAllowedCharacters: letras),
              let url = URL(string: sitio + escapada + "?app=1") else {
            termino(ruta, copia, nil, nil)
            return
        }
        var pedido = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        // Se presenta igual que el juego: el hosting (o Cloudflare) no tiene que verla distinta.
        pedido.setValue(agente ?? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) AOForeverIOSApp/1",
                        forHTTPHeaderField: "User-Agent")
        if Self.fecha(copia) != nil, let marca = try? String(contentsOf: Self.marca(copia), encoding: .utf8), marca.count > 1 {
            pedido.setValue(String(marca.dropFirst()), forHTTPHeaderField: marca.hasPrefix("E") ? "If-None-Match" : "If-Modified-Since")
        }
        sesion.dataTask(with: pedido) { [weak self] datos, respuesta, _ in
            self?.termino(ruta, copia, datos, respuesta as? HTTPURLResponse)
        }.resume()
    }

    private func termino(_ ruta: String, _ copia: URL, _ datos: Data?, _ respuesta: HTTPURLResponse?) {
        var entrega: Data?
        var fallo: (hasta: Date, noExiste: Bool)?
        if let respuesta, respuesta.statusCode == 200, let datos, Self.sirve(datos, ruta, respuesta.mimeType) {
            Self.guardar(datos, copia, respuesta)
            entrega = datos
        } else {
            entrega = Self.leer(copia)
            if respuesta?.statusCode == 304, entrega != nil {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: copia.path)
            } else {
                if respuesta?.statusCode == 304 { try? FileManager.default.removeItem(at: Self.marca(copia)) }
                let noExiste = respuesta?.statusCode == 404 || respuesta?.statusCode == 410
                fallo = (Date().addingTimeInterval(noExiste ? 600 : 60), noExiste)
            }
        }
        candado.lock()
        let esperan = enCurso.removeValue(forKey: ruta) ?? []
        fallos[ruta] = fallo
        candado.unlock()
        for seguir in esperan { seguir(entrega, fallo?.noExiste ?? false) }
    }

    /// ¿Es el archivo, y no la pagina de error del hosting ni un pedazo?
    private static func sirve(_ datos: Data, _ ruta: String, _ mime: String?) -> Bool {
        if datos.isEmpty || datos.count > 64 << 20 || (mime ?? "").lowercased().contains("html") { return false }
        switch (ruta as NSString).pathExtension.lowercased() {
        case "png":
            return datos.starts(with: [0x89, 0x50, 0x4E, 0x47])
        case "jpg", "jpeg":
            return datos.starts(with: [0xFF, 0xD8])
        case "json":
            let ignora: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF]
            guard let primero = datos.first(where: { !ignora.contains($0) }),
                  let ultimo = datos.last(where: { !ignora.contains($0) }) else { return false }
            return (primero == UInt8(ascii: "{") && ultimo == UInt8(ascii: "}"))
                || (primero == UInt8(ascii: "[") && ultimo == UInt8(ascii: "]"))
        default:
            let inicio = String(decoding: datos.prefix(9), as: UTF8.self).lowercased()
            return !inicio.hasPrefix("<!doctype") && !inicio.hasPrefix("<html")
        }
    }

    private static func marca(_ copia: URL) -> URL { copia.appendingPathExtension("marca") }

    private static func fecha(_ copia: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: copia.path))?[.modificationDate] as? Date
    }

    private static func leer(_ copia: URL) -> Data? { try? Data(contentsOf: copia, options: .mappedIfSafe) }

    /// La marca del hosting (ETag, o la fecha) va a un archivo aparte y se escribe ultima: si se corta a la mitad, se baja de nuevo.
    private static func guardar(_ datos: Data, _ copia: URL, _ respuesta: HTTPURLResponse) {
        let fm = FileManager.default
        try? fm.removeItem(at: marca(copia))
        do {
            try fm.createDirectory(at: copia.deletingLastPathComponent(), withIntermediateDirectories: true)
            try datos.write(to: copia, options: .atomic)
        } catch {
            return // disco lleno: se ve igual, solo que no queda guardado
        }
        if let etiqueta = respuesta.value(forHTTPHeaderField: "ETag") {
            try? ("E" + etiqueta).write(to: marca(copia), atomically: true, encoding: .utf8)
        } else if let cambio = respuesta.value(forHTTPHeaderField: "Last-Modified") {
            try? ("M" + cambio).write(to: marca(copia), atomically: true, encoding: .utf8)
        }
    }
}
