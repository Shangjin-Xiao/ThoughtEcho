<div align="center">
  <a href="https://note.shangjinyun.cn/">
    <img src="https://img.shangjinyun.cn/projects/thoughtecho/readme-banner-en.png" alt="ThoughtEcho - AI-Powered Inspiration Notebook" width="100%">
  </a>

  # ThoughtEcho (心迹)

  <p align="center">
    <b>📝 あなただけの AI インスピレーションノート · 思いついたらすぐ記録、読んだらすぐ抜粋、あとはAIにおまかせ。</b><br>
    <b>Your Personal AI-Powered Inspiration Notebook — Jot it down, clip what you read, let AI sort out the rest.</b>
  </p>

  <p align="center">
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases/latest">
      <img src="https://img.shields.io/github/v/release/Shangjin-Xiao/ThoughtEcho?style=flat-square&color=3cb371" alt="Latest Release">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases">
      <img src="https://img.shields.io/github/downloads/Shangjin-Xiao/ThoughtEcho/total?style=flat-square&color=0078D7" alt="Total Downloads">
    </a>
    <a href="https://flutter.dev/">
      <img src="https://img.shields.io/badge/Flutter-3.29+-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter 3.29+">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho">
      <img src="https://img.shields.io/badge/Platform-Windows%20%7C%20Android%20%7C%20iOS-informational?style=flat-square" alt="Platform: Windows | Android | iOS">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/stargazers">
      <img src="https://img.shields.io/github/stars/Shangjin-Xiao/ThoughtEcho?style=flat-square&color=FFD700" alt="GitHub Stars">
    </a>
    <a href="https://github.com/Shangjin-Xiao/ThoughtEcho/blob/main/LICENSE">
      <img src="https://img.shields.io/github/license/Shangjin-Xiao/ThoughtEcho?style=flat-square" alt="License: MIT">
    </a>
  </p>

  <p align="center">
    <a href="README.md"><b>English</b></a> •
    <a href="README_CN.md"><b>简体中文</b></a> •
    <a href="README.zh-Hant.md"><b>繁體中文</b></a> •
    <a href="README_JA.md"><b>日本語</b></a> •
    <a href="README_KO.md"><b>한국어</b></a> •
    <a href="README.tr.md"><b>Türkçe</b></a> •
    <a href="https://note.shangjinyun.cn/"><b>公式サイト</b></a> •
    <a href="docs/USER_MANUAL.md"><b>ユーザーマニュアル</b></a> •
    <a href="https://note.shangjinyun.cn/user-guide.html"><b>Webガイド</b></a>
  </p>

  <h3>📥 ダウンロード</h3>
  <p align="center">
    <a href="https://apps.microsoft.com/detail/9NC7GDG6KFMC"><img src="https://get.microsoft.com/images/ja%20dark.svg" height="44" align="middle" alt="Microsoft Store から入手"></a>
    &nbsp;&nbsp;&nbsp;
    <a href="https://play.google.com/store/apps/details?id=com.shangjin.thoughtecho"><img src="https://play.google.com/intl/en_us/badges/static/images/badges/ja_badge_web_generic.png" height="56" align="middle" alt="Google Play で入手"></a>
  </p>

  <p><sub>Windows: Microsoft Store 推奨（自動更新対応） · Android: Google Play 推奨（自動更新対応）、<a href="https://github.com/Shangjin-Xiao/ThoughtEcho/releases/latest">GitHub Releases</a> から 64-bit APK もダウンロード可能</sub></p>
  <p><sub>🌍 <b>多言語対応:</b> <b>日本語</b>、<b>English</b>、<b>简体中文</b>、<b>繁體中文</b>、<b>한국어</b>、<b>Français</b> を完全サポート（ドイツ語、スペイン語等は順次対応中）</sub></p>

</div>

---

> **ThoughtEcho（心迹）** は、エレガントでローカルファースト、AI駆動のクロスプラットフォームなインスピレーションノート＆引用抜粋アプリです。
> **ThoughtEcho** is an elegant, local-first, AI-powered cross-platform inspiration and quote notebook designed to capture fleeting thoughts, organize reading excerpts, and unlock deeper creative potential.

---

## 🌟 なぜ ThoughtEcho なのか？

- 🔒 **ローカルファースト＆プライバシー保護**: すべてのデータは SQLite と SharedPreferences で端末ローカルに100%保持され、API キーなどの機密情報は `flutter_secure_storage` で暗号化保存されます。機密ノートは非公開タグと生体認証（指紋 / Face ID / Windows Hello）で保護され、バックアップ復元・LAN 同期にも生体認証ゲートを実装。任意の診断・統計（Sentry / Aptabase）はデフォルトで完全にオフです。
- 💡 **Thoughter AI エージェント＆長期記憶**: OpenAI 互換のマルチプロバイダー AI アーキテクチャ（Ollama Cloud/ローカル、OpenAI、DeepSeek、Gemini、OpenRouter［Claude 等に対応］、SiliconFlow など）。主力/軽量モデルまたは機能別の柔軟なモデル割り当てと、長期記憶・バックグラウンド夢見整理（Dreaming）を搭載。
- ✍️ **リッチメディア＆コンテキスト記録**: Quill によるリッチテキスト装飾、マルチメディア添付（画像・ライブフォト・音声・動画）、デスクトップショートカット対応。周辺スポット名、位置情報、天気、時間帯を自動記録。
- 🗺️ **マップの思い出・定期インサイト＆シェアカード生成**: OpenStreetMap による思い出フットプリントマップ、週次・月次・年間の振り返りインサイト、21 種類のテンプレートによる AI 名言シェアカード生成。
- 🔄 **設定不要のマルチデバイス同期**: LocalSend LAN 直接高速同期（mDNS 検出・暗号化 TLS 転送）および WebDAV クラウド同期。ノート、メディア、AI 会話履歴、有効時の長期記憶をシームレスに同期。
- 🎨 **こだわりのテーマとタイポグラフィ**: 「紙と墨」「素箋」スタイル（4 色の墨色・内蔵セリフ体・テーマ連動の自前描画アニメーション）および Material 3 ダイナミックカラーパレット。

<br>

## ✨ 主な機能

<div align="center">
  <table>
    <tr>
      <td align="center" width="33%"><b>✍️ リッチテキストノート</b><br>Quill リッチテキスト装飾、マルチメディア添付（画像/音声/動画）、プレーン＆リッチの二重保存</td>
      <td align="center" width="33%"><b>✨ Thoughter AI エージェント</b><br>エージェントツール呼び出し、専用の長期記憶データベース、対話型クリエイティブアシスタント</td>
      <td align="center" width="33%"><b>📊 インサイトとレポート</b><br>AI 定期インサイト、年間レビューレポート、創作リズムと執筆傾向の分析</td>
    </tr>
    <tr>
      <td align="center"><b>🏷️ タグ・検索＆一括操作</b><br>複数タグフィルター、統一マルチ選択一括操作（タグ編集/コピー/PDF出力/削除）、高速ローカル SQLite 検索</td>
      <td align="center" width="33%"><b>🎯 AI カード生成</b><br>21 種類のアートテンプレートでノートを美しい共有カードにワンタップ変換</td>
      <td align="center"><b>📦 メディア＆バックアップ</b><br>大容量ファイルのストリーミングチャンク処理、ZIP 完全バックアップ/復元、増分同期</td>
    </tr>
    <tr>
      <td align="center"><b>🗺️ マップの思い出＆コンテキスト</b><br>周辺スポット選択、OpenStreetMap 足跡マップ、天気・時間帯の自動記録</td>
      <td align="center"><b>🙈 プライバシー保護</b><br>非公開タグ + 生体認証（指紋 / Face ID / Windows Hello）ロック解除＆復元・同期ゲート</td>
      <td align="center"><b>💾 下書き自動保存</b><br>リアルタイム自動保存、クラッシュ復元、デスクトップショートカット（Ctrl/Cmd+S）</td>
    </tr>
    <tr>
      <td align="center"><b>⚡ クイックキャプチャ＆スマート通知</b><br>クリップボード監視、Android システム抜粋、今日の一言、通知からのクイックお気に入り</td>
      <td align="center"><b>🎨 手触りのあるテーマ</b><br>「紙と墨」「素箋」（4 色の墨色・内蔵セリフ体）、自前描画アニメーション＆ Material 3</td>
      <td align="center"><b>🔄 マルチデバイス同期</b><br>LocalSend LAN 直接転送 + WebDAV クラウド同期（ノート・メディア・AI 会話・長期記憶）</td>
    </tr>
  </table>
</div>

## 📸 アプリケーション スクリーンショット

### ホーム画面
<div align="center">
  <img src="https://img.shangjinyun.cn/projects/thoughtecho/l10n/ja/home_page.jpg" alt="ホーム画面" width="400">
</div>

## 🛠️ 技術スタック

<div align="center">
  <table>
    <tr>
      <td align="center"><b>フレームワーク</b></td>
      <td>Flutter (Dart) - モダンでリアクティブなマルチプラットフォーム UI フレームワーク</td>
    </tr>
    <tr>
      <td align="center"><b>状態管理</b></td>
      <td>Provider - リアクティブな状態管理と依存性注入</td>
    </tr>
    <tr>
      <td align="center"><b>ローカルデータベース</b></td>
      <td>sqflite (モバイル) & sqflite_common_ffi (デスクトップ SQLite FFI)</td>
    </tr>
    <tr>
      <td align="center"><b>リッチテキストエンジン</b></td>
      <td>flutter_quill - 画像、ライブフォト、音声、動画の埋め込みに対応したリッチタイポグラフィ</td>
    </tr>
    <tr>
      <td align="center"><b>AI アーキテクチャ</b></td>
      <td>openai_dart OpenAI 互換プロトコル（プリセット：Ollama Cloud/ローカル、OpenAI、OpenRouter、DeepSeek、SiliconFlow、Zhipu GLM、Moonshot Kimi、Alibaba Bailian、Volcengine Ark、Google Gemini、LM Studio、カスタム）</td>
    </tr>
    <tr>
      <td align="center"><b>マップ＆位置情報</b></td>
      <td>flutter_map + OpenStreetMap タイル + flutter_map_marker_cluster + geolocator / geocoding</td>
    </tr>
    <tr>
      <td align="center"><b>ストレージ＆セキュリティ</b></td>
      <td>SQLite + SharedPreferences (ローカル保存と設定管理) + flutter_secure_storage (暗号化 API キー保存)</td>
    </tr>
    <tr>
      <td align="center"><b>マルチデバイス同期</b></td>
      <td>LocalSend (LAN mDNS 検出 & 暗号化 TLS 転送) + WebDAV クラウド同期</td>
    </tr>
    <tr>
      <td align="center"><b>メディア処理</b></td>
      <td>大容量ファイルのストリーミングチャンク処理、スマートキャッシュ、最適化</td>
    </tr>
    <tr>
      <td align="center"><b>対応プラットフォーム</b></td>
      <td>Windows、Android、iOS（※ Web プラットフォームは非対応）</td>
    </tr>
  </table>
</div>

## 🚀 クイックスタート

1. **前提条件**

   Flutter 3.29+ および Dart 3.5+ がインストールされていることを確認してください。`flutter doctor` を実行して環境を確認します：
   ```bash
   flutter doctor
   ```

2. **リポジトリのクローン**
   ```bash
   git clone https://github.com/Shangjin-Xiao/ThoughtEcho.git
   cd ThoughtEcho
   ```

3. **依存関係のインストール**
   ```bash
   flutter pub get
   ```

4. **アプリケーションの実行**
   ```bash
   flutter run
   ```

5. **AI サービスの設定（任意）**

   **設定 → AI設定** に移動し、お好みの AI プロバイダー（例：DeepSeek、Ollama、OpenAI 等）を選択して API キーを入力すると、AI Q&A や Thoughter エージェント、定期インサイトが利用可能になります。

## 🗺️ 開発ロードマップ

<div align="center">
  <table>
    <tr>
      <th>完了済み ✅</th>
      <th>長期計画 💡</th>
    </tr>
    <tr>
      <td>
        • マルチメディア対応リッチテキストエディタ（画像・ライブフォト・音声・動画）＆ショートカット<br>
        • OpenAI 互換のマルチ AI プロバイダー＆機能別モデル割り当て<br>
        • 長期記憶・Dreaming 整理・対話型ガイドを備えた Thoughter AI エージェント<br>
        • AI による著者・引用元の自動抽出<br>
        • 「紙と墨」「素箋」「Material 3」テーマ、4 色の墨色＆テーマ連動アニメーション<br>
        • 21 種類の共有テンプレート付き AI カード生成<br>
        • ノート統一マルチ選択＆一括操作（タグ編集、コピー、PDF 出力、ゴミ箱管理）<br>
        • マップの思い出（OpenStreetMap 足跡）＆周辺スポット選択<br>
        • 大容量ファイルストリーミング＆完全 ZIP バックアップ/復元（AI 会話・有効時の長期記憶含む）<br>
        • LocalSend LAN 直接転送＆WebDAV クラウド同期<br>
        • スマートジオコーディング検索＆天気情報の自動記録<br>
        • クリップボード検知、Android システム抜粋＆通知クイックお気に入り<br>
        • 定期的なスマートインサイト＆年間レポート<br>
        • 生体認証による非公開ノート保護＆復元・同期セキュリティゲート<br>
        • リアルタイム下書き自動保存＆クラッシュ復元<br>
        • 多言語対応（日本語/英語/簡体字/繁体字/韓国語/フランス語を完全サポート）<br>
        • Windows デスクトップアプリ（MSIX インストーラー）＆iOS 対応<br>
        • テーマライブプレビュー付きアプリ内リリースノート
      </td>
      <td>
        <b>🔥 スマート入力の拡張</b><br>
        • AI 自然言語セマンティック検索<br>
        • 音声からテキストへのクイックキャプチャ強化<br>
        • カメラ OCR テキスト認識<br><br>
        <b>🌍 ユーザー体験と知識の整理</b><br>
        • インタラクティブなノートテーマ＆カスタム紙質テクスチャ<br>
        • ナレッジグラフのリンク＆トピッククラスタリング<br><br>
        <b>✨ オンデバイス AI の探求</b><br>
        • オンデバイス軽量オフライン LLM 推論<br>
        • ローカルオフライン OCR＆オフライン音声認識<br>
        • 他社製ノート形式のインポート/エクスポート対応拡充
      </td>
    </tr>
  </table>
</div>

> 📝 より詳細な技術ドキュメントについては、[プロジェクト概要](docs/project-overview.md) および [ユーザーマニュアル](docs/USER_MANUAL.md) をご覧ください。

## 🤝 コントリビューション

ThoughtEcho へのあらゆる貢献を歓迎します！

1. **問題の報告や機能リクエスト**: [GitHub Issues](https://github.com/Shangjin-Xiao/ThoughtEcho/issues) に Issue を作成してください。
2. **多言語化への協力 🌍**:
   - 未翻訳言語（ドイツ語、スペイン語など）の翻訳補完
   - 既存の翻訳（日本語、英語、簡体字、繁体字、韓国語、フランス語）のブラッシュアップ
3. **コードでの貢献**:
   - リポジトリをフォークし、ブランチ `feature/YourFeature` または `fix/YourBugFix` を作成
   - 解析（flutter analyze）とテストを通過することを確認
   - 変更内容を明確に記述して Pull Request を作成
4. **プロジェクトの応援**: ThoughtEcho リポジトリに Star ⭐ を付けて周りに広めてください！

## 📄 ライセンス

本プロジェクトは [MIT License](LICENSE) の下で公開されています。自由にご利用・改変・再配布いただけます。

## 🙏 謝辞

以下のオープンソースプロジェクトおよびサービス提供者に感謝申し上げます：
- [Flutter](https://flutter.dev/) - クロスプラットフォーム UI フレームワーク
- [LocalSend](https://github.com/localsend/localsend) - ローカルネットワーク同期プロトコル
- [Sentry](https://sentry.io/) - アプリケーションクラッシュ＆構造化ログ監視
- [Hitokoto](https://hitokoto.cn/) - 中国語今日の一言プロバイダー
- [ZenQuotes](https://zenquotes.io/) - 英語今日の一言プロバイダー
- [API Ninjas Quotes API](https://api-ninjas.com/api/quotes) - カテゴリ別名言プロバイダー
- [Meigen Oshieruyo](https://meigen.doodlenote.net/) - 日本語名言プロバイダー
- [Korean Advice](https://korean-advice-open-api.vercel.app/) - 韓国語名言プロバイダー
- [Open-Meteo](https://open-meteo.com/) - 気象データサービス
- [OpenStreetMap](https://www.openstreetmap.org/) & [Nominatim](https://nominatim.openstreetmap.org/) - マップタイル＆ジオコーディングサービス
