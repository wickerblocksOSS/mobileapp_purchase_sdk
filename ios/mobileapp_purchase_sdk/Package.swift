// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "mobileapp_purchase_sdk",
    platforms: [.iOS(.v15)],
    products: [.library(name: "mobileapp-purchase-sdk", targets: ["mobileapp_purchase_sdk"])],
    dependencies: [.package(name: "FlutterFramework", path: "../FlutterFramework")],
    targets: [.target(name: "PurchaseKEM", exclude: ["mlkem", "LICENSE"], sources: ["PurchaseKEM.c"], publicHeadersPath: "include"), .target(
        name: "mobileapp_purchase_sdk",
        dependencies: ["PurchaseKEM", .product(name: "FlutterFramework", package: "FlutterFramework")],
        linkerSettings: [.linkedLibrary("sqlite3")]
    )]
)
