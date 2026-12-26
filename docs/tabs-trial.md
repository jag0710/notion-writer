# Notion Writer タブ試験版の引き継ぎ

基点は v1.4.3（`c36a828`）。作業ブランチは `feat/draft-tabs-and-recovery`。採用の指示があるまで main へのマージ、タグ付け、正式配布は行わない。

## 試験版の境界

- `bash scripts/build.sh --tabs-trial` で Build 21 を作成。識別子は `io.github.jag0710.notion-writer.trial.tabs`。設定、キーチェーン、下書きは従来の試験版・正式版と別。
- `~/Library/Application Support/Notion Writer Tabs Trial/` に保存する。実際のNotionへ送信するには試験版で接続設定が必要。
- 旧形式の下書きは1タブとして読み込み、次の書き込みで保存先単位のタブ配列と選択位置に移行する。旧版から新形式は読めない。正式採用時は旧データのバックアップとダウングレードの扱いを確認する。
- 「クリア」と「タブを閉じた」はローカルの復元専用。履歴の保存上限は送信分と共通。画像整理では全タブと履歴を参照する。タブを切り替えると元の入力欄の取り消し履歴はリセットする。

## 検証

`swift run --scratch-path work/build NotionWriterVerify` と `bash scripts/verify-app.sh` を実行する。後者はWebKitの処理を含むため、末尾の `PASS: app-level verification` まで確認する。通常のテストでは実際のSafari操作やNotion送信は行わない。

手動ではSafariで開いたGeminiの4往復とGoogle AI Studioの2往復で取得プレビューを確認した。各発言の先頭・末尾と順序を照合し、保存前にキャンセルした。公開用のテストデータは合成したものに限る。

AI Studioではスクロールで入れ替わる発言を表示位置ごとに読み、同じ位置の内容をまとめる。最大12か所を巡回し、元のスクロール位置に戻す。長い対話、読み込みに時間がかかる対話、サービスの画面構造の変更では欠落しうる。取得件数と先頭・末尾を確認する。AI Studioの保存ファイルと貼り付けも引き続き利用できる。Safariの設定手順はREADMEを参照。
