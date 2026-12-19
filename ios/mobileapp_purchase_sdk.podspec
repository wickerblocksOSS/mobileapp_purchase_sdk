Pod::Spec.new do |s|
  s.name = 'mobileapp_purchase_sdk'
  s.version = '1.0.0-dev.58'
  s.summary = 'Flutter in-app purchases with StoreKit 2.'
  s.description = 'Native iOS implementation of the mobileapp_purchase_sdk Flutter plugin.'
  s.homepage = 'https://pub.dev/packages/mobileapp_purchase_sdk'
  s.license = { :type => 'MIT', :file => '../LICENSE' }
  s.author = 'Wickerblocks'
  s.source = { :path => '.' }
  s.source_files = 'mobileapp_purchase_sdk/Sources/mobileapp_purchase_sdk/**/*.swift', 'mobileapp_purchase_sdk/Sources/PurchaseKEM/PurchaseKEM.c', 'mobileapp_purchase_sdk/Sources/PurchaseKEM/include/*.h'
  s.preserve_paths = 'mobileapp_purchase_sdk/Sources/PurchaseKEM/mlkem/**/*', 'mobileapp_purchase_sdk/Sources/PurchaseKEM/LICENSE'
  s.dependency 'Flutter'
  s.libraries = 'sqlite3'
  s.platform = :ios, '15.0'
  s.swift_version = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
