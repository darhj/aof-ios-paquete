import UIKit
import AVFoundation

/// Arranque de la app. Sin storyboard: una sola ventana con el juego.
///
/// 08-12-2026 — CICLO DE VIDA CON ESCENAS (UIScene), OBLIGATORIO DESDE EL SDK DE iOS 27:
/// Apple (TN3187) exige que toda app compilada con el SDK de iOS 27 (Xcode 27) use el ciclo
/// de vida con escenas; si no, UIKit la corta AL ABRIR (assert = "The app crashed on launch").
/// Desde el 18-11-2026 la nube compila iOS con Xcode 27 (ios-appstore.yml, runs-on: xcode-27):
/// Apple rechazo la 1.52 por crash al abrir (y la 1.45, la primera compilada asi, tambien
/// quedo rechazada). Ahora:
///  - iPhone y Mac (los dos Info.plist traen UIApplicationSceneManifest; el de la Mac desde
///    el 08-12-2026, asi ya queda lista para cuando su nube pase de Xcode 26 a Xcode 27): la
///    ventana la arma SceneDelegate, que esta ABAJO en este mismo archivo a proposito: los dos
///    pbxproj (plantilla y mac) compilan solo AppDelegate/JuegoViewController/ManejadorRecursos,
///    y asi no hay que tocarlos.
///  - Si algun Info.plist llegara SIN el manifiesto, la ventana se arma aca como antes
///    (arranque clasico), para que la app nunca quede sin pantalla.
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {

    var window: UIWindow?

    /// true si el Info.plist declara escenas (iPhone y Mac). false = arranque clasico.
    static var usaEscenas: Bool {
        Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest") != nil
    }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {

        // AUDIO. Sin esto el juego queda MUDO con el interruptor de silencio del iPhone
        // puesto, que es como la mayoría de la gente lleva el teléfono. La categoría
        // .playback dice "esto es contenido, no un sonido de interfaz" y suena igual.
        // .mixWithOthers para no cortarle la música al que está escuchando algo.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Si falla, el juego anda igual: se pierde el sonido con el silencio activado.
            NSLog("AOForever: no se pudo configurar el audio (%@)", error.localizedDescription)
        }

        // Con escenas la ventana la crea SceneDelegate: crearla tambien aca arrancaria DOS
        // juegos. Sin escenas (Info.plist sin manifiesto) se arma aca, como antes.
        if !Self.usaEscenas {
            let w = UIWindow(frame: UIScreen.main.bounds)
            Self.armarVentana(w)
            window = w
        }
        return true
    }

    /// Escena principal (iPhone y Mac): se nombra el delegado tambien por codigo (ademas del
    /// Info.plist), asi la ventana aparece aunque el nombre del Info.plist no se resolviera.
    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let nombre: String? = connectingSceneSession.role == .windowApplication ? "Default Configuration" : nil
        let cfg = UISceneConfiguration(name: nombre, sessionRole: connectingSceneSession.role)
        cfg.delegateClass = SceneDelegate.self
        return cfg
    }

    /// Lo comun a los dos arranques: fondo negro, el juego y, en Mac, la ventana.
    static func armarVentana(_ w: UIWindow) {
        w.backgroundColor = .black
        w.rootViewController = JuegoViewController()
        w.makeKeyAndVisible()

        #if targetEnvironment(macCatalyst)
        // APP DE MAC (Mac Catalyst): misma app, en una ventana. Este bloque NO existe en
        // el binario de iPhone (se compila solo para Mac).
        //  - Tamano minimo: por debajo de esto la interfaz de escritorio del juego (la
        //    misma que la web) queda inutilizable.
        //  - Sin barra de titulo: el juego ocupa la ventana entera, como en el navegador
        //    a pantalla completa. La ventana se sigue moviendo/cerrando con las teclas y
        //    los bordes.
        if let escena = w.windowScene {
            escena.sizeRestrictions?.minimumSize = CGSize(width: 960, height: 640)
            escena.titlebar?.titleVisibility = .hidden
            escena.titlebar?.toolbar = nil
        }
        #endif
    }
}

/// Escena principal (iPhone y Mac): crea la ventana del juego. Ver el comentario de AppDelegate.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(_ scene: UIScene,
               willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        // Solo la escena de la app. Una pantalla externa (AirPlay/cable) llega con otro rol
        // y se deja en espejo como siempre: si se le pusiera ventana, arrancaria OTRO juego.
        guard session.role == .windowApplication,
              let escena = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: escena)
        AppDelegate.armarVentana(w)
        window = w
    }
}
