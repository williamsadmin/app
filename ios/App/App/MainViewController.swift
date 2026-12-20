import UIKit
import Capacitor

/// The app's main screen: Capacitor's web view, plus Homestead's own
/// native plugins.
class MainViewController: CAPBridgeViewController {
    override open func capacitorDidLoad() {
        bridge?.registerPluginInstance(WidgetBridgePlugin())
    }
}
