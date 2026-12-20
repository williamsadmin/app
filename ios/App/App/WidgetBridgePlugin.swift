import Foundation
import Capacitor
import WidgetKit

/// Lets the web pages hand the widgets what they need to fetch data on
/// their own: the Supabase address, its public key and this phone's widget
/// key. Stored in the App Group the app shares with the widgets.
@objc(WidgetBridgePlugin)
public class WidgetBridgePlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "WidgetBridgePlugin"
    public let jsName = "WidgetBridge"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "setKey", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "clear", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reload", returnType: CAPPluginReturnPromise)
    ]

    static let appGroup = "group.uk.co.williamsadmin.app"

    @objc func setKey(_ call: CAPPluginCall) {
        guard let key = call.getString("key"),
              let url = call.getString("url"),
              let anonKey = call.getString("anonKey") else {
            call.reject("key, url and anonKey are needed")
            return
        }
        let shared = UserDefaults(suiteName: Self.appGroup)
        let changed = shared?.string(forKey: "widgetKey") != key
        shared?.set(key, forKey: "widgetKey")
        shared?.set(url, forKey: "supabaseUrl")
        shared?.set(anonKey, forKey: "supabaseAnonKey")
        if changed { shared?.removeObject(forKey: "lastData") }
        WidgetCenter.shared.reloadAllTimelines()
        call.resolve()
    }

    @objc func clear(_ call: CAPPluginCall) {
        let shared = UserDefaults(suiteName: Self.appGroup)
        for k in ["widgetKey", "supabaseUrl", "supabaseAnonKey", "lastData"] {
            shared?.removeObject(forKey: k)
        }
        WidgetCenter.shared.reloadAllTimelines()
        call.resolve()
    }

    @objc func reload(_ call: CAPPluginCall) {
        WidgetCenter.shared.reloadAllTimelines()
        call.resolve()
    }
}
