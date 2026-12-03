version = "0.10.0"

Pod::Spec.new do |s|
  s.name                      = 'peachpayments-hyperswitch-ios-authentication'
  s.version                   =  version
  s.summary                   = 'Hyperswitch Authentication SDK'
  s.description               = 'Authentication module for Hyperswitch SDK - handles 3DS authentication flows'
  s.homepage                  = 'https://hyperswitch.io/'
  s.author                    = 'Hyperswitch'
  s.license                   = { type: 'Apache-2.0', file: 'LICENSE' }
  s.platform                  = :ios
  s.ios.deployment_target     = '15.1'
  s.swift_version             = '5.0'
  s.source                    = { :http => "https://github.com/peach-payments/hyperswitch-sdk-ios/releases/download/v#{s.version}/hyperswitch-sdk-ios-#{s.version}.zip" }
  s.module_name               = 'HyperswitchAuthentication'

  s.subspec 'core' do |core|
    core.source_files = 'hyperswitchSDK/AuthenticationModule/**/*.{m,swift,h}'
    core.dependency 'peachpayments-hyperswitch-ios-authentication/common'
  end

  s.subspec 'netcetera3ds' do |netcetera3ds|
    # Only vendor the ThreeDS_SDK binary here. The React-Native bridge sources in
    # frameworkgen/3ds/Source belong to the MAIN pod's netcetera3ds subspec (they import
    # React headers); this authentication pod is React-free and reaches ThreeDS_SDK via the
    # `#if canImport(ThreeDS_SDK)`-guarded NetceteraProvider in `core`.
    netcetera3ds.vendored_frameworks = 'frameworkgen/3ds/Frameworks/ThreeDS_SDK.xcframework'
    netcetera3ds.dependency 'peachpayments-hyperswitch-ios-authentication/core'
  end

  # NOTE: the `trident` and `cardinal` subspecs were dropped from this fork. Their providers
  # (TridentProvider.swift / CardinalProvider.swift) compile via `#if canImport(...)` guards, so
  # `core` builds without them, but the external pods Trident3DS / CardinalMobile are not on the
  # CocoaPods CDN. Re-add the subspecs (and have consumers add the vendor spec sources) if those
  # 3DS providers are shipped.

  s.subspec 'common' do |common|
    common.source_files = 'hyperswitchSDK/Shared/**/*.{m,swift,h}'
  end

  s.default_subspec = 'core', 'common'
end
