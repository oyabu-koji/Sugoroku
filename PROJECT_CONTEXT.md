# Sugoroku の開発環境

2〜4人が各自の iPhone を持ち寄り、インターネット接続なしで遊ぶ世界旅行すごろく。ゲームの仕様は [Ideas.md](Ideas.md) を参照する。

## Xcode プロジェクト

[Sugoroku.xcodeproj](Sugoroku.xcodeproj) を開き、`Sugoroku` スキームを選ぶ。アプリのエントリーポイントは [SugorokuApp.swift](Sugoroku/SugorokuApp.swift)。ビルド構成は Debug と Release。

| ターゲット | 用途 |
| --- | --- |
| `Sugoroku` | SwiftUI アプリ |
| `SugorokuTests` | Swift Testing による単体テスト |
| `SugorokuUITests` | XCTest による UI テスト |

## 開発環境と対象端末

2026-12-11 に確認した環境は Apple Silicon、macOS 27.2.1、Xcode 27.2（27B52）、iOS SDK・iOS Simulator SDK 27.2。Swift コンパイラは 6.4.2 で、各ターゲットの Swift 言語モードは 5（`SWIFT_VERSION = 5.0`）。

最低対応 OS は iOS 27.0、対象端末は iPhone のみ。この 2 項目はプロジェクト共通設定に置き、アプリ・単体テスト・UI テストが継承する。アプリの画面方向は正位置の縦向き（`UIInterfaceOrientationPortrait`）に固定する。

初期版の開発言語は日本語（`ja`）。[アプリの Info.plist](Sugoroku-Info.plist) にローカルネットワークと QR 読み取り用カメラの使用目的を日本語で宣言した。すごろく用 Bonjour サービス種別は `_sugoroku._tcp` とし、今後の通信実装では登録と探索の両方でこの値を使う。

## ビルドとテスト

### 2026-12-11 の検証結果

| 確認項目 | 結果 |
| --- | --- |
| ターゲット設定 | iPhone 実機用 SDK と Simulator 用 SDK のそれぞれで、Debug・Release ともに 3 ターゲットの最低 OS は 27.0、デバイスファミリーは iPhone（`1`）。 |
| Debug ビルド | iOS Simulator SDK 27.2 で成功。生成されたアプリと両テストバンドルの最低 OS と端末種別も一致。アプリの Info.plist には縦向き 1 種類、日本語の開発言語、使用目的と Bonjour サービス宣言を確認。 |
| アプリ起動 | iOS 27.0（24A434）の iPhone 18 Pro Simulator にインストールして起動。SwiftUI テンプレートの初期画面を縦向きで確認。 |
| 単体・UI テスト | 同じ Simulator で既存テスト 3 件がすべて成功。Swift Testing のテンプレート 1 件（アサーションなし）、XCTest の起動と起動性能の 2 件。失敗・スキップともに 0 件。 |
| Git 管理対象 | 共有プロジェクト設定とアプリ用 plist は管理対象。DerivedData、ビルド結果、個人用の `xcuserdata` は除外。既存の個人用スキーム設定はローカルに保持。 |

今回確認した範囲は開発基盤とテンプレートの起動まで。端末間通信、QR 読み取り、実機での権限ダイアログは機能実装後に検証する。

### 再現手順

リポジトリのルートから実行する。テストには `Sugoroku` テストプランを使う。`SIMULATOR_UDID` に手元の iOS 27.0 の iPhone Simulator の識別子を設定する。

```sh
xcrun simctl list devices available
xcodebuild -project Sugoroku.xcodeproj -scheme Sugoroku -showdestinations
xcodebuild -project Sugoroku.xcodeproj -scheme Sugoroku -configuration Debug \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath DerivedData build
xcrun simctl bootstatus "$SIMULATOR_UDID" -b
xcrun simctl install "$SIMULATOR_UDID" DerivedData/Build/Products/Debug-iphonesimulator/Sugoroku.app
xcrun simctl launch "$SIMULATOR_UDID" com.oyabu.Sugoroku
xcodebuild -project Sugoroku.xcodeproj -scheme Sugoroku -configuration Debug \
  -testPlan Sugoroku -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
  -derivedDataPath DerivedData -parallel-testing-enabled NO test
```
