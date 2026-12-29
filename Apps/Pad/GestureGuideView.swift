import PadBridgeKit
import SwiftUI

extension TouchInterpreter.Mode {
    var title: String {
        switch self {
        case .scroll: "直接タップ・スクロール"
        case .drag: "直接タップ・ドラッグ"
        case .trackpad: "トラックパッド"
        }
    }

    var symbol: String {
        switch self {
        case .scroll: "hand.tap"
        case .drag: "hand.draw"
        case .trackpad: "cursorarrow"
        }
    }

    var hint: String {
        switch self {
        case .scroll: "タップでクリック、1 本指でスクロール"
        case .drag: "1 本指でドラッグ、2 本指でスクロール"
        case .trackpad: "1 本指で移動、タップでカーソルの位置をクリック"
        }
    }
}

/// iPad での操作と、それに対応する接続先での動作の一覧。「…」から開く。
struct GestureGuideView: View {
    @Environment(\.dismiss) private var dismiss
    var isWindows = false

    private struct Item: Identifiable {
        let gesture: String
        let action: String
        var id: String { gesture }
    }

    private var sections: [(title: String, items: [Item])] {
        [("指の操作", [
            Item(gesture: "直接／パッド", action: "タップで切り替え。指や矢印のアイコンだけのときも同じです。長押しで操作方法を選択"),
            Item(gesture: "直接タップ・スクロール", action: "触れた位置をクリック。1 本指でスクロール"),
            Item(gesture: "直接タップ・ドラッグ", action: "触れた位置をクリック。1 本指でそのままドラッグ"),
            Item(gesture: "トラックパッド", action: "指を滑らせてポインタを移動。どこをタップしてもポインタの位置をクリック"),
        ]), ("操作パネル", [
            Item(gesture: "スライダーのボタン", action: "コピー・検索・保存・タブやウインドウの切り替え。キーボードの「編集」からも開けます"),
            Item(gesture: "設定", action: "指の速さやスクロールの向き、リングの表示を変更。接続前は歯車から開けます"),
            Item(gesture: "固定バー", action: "よく使う操作を最大 12 個まで選択。「編集」で並べ替え。バーは横にスクロールできます"),
            Item(gesture: "全体を表示", action: "ピンチで拡大した画面を元の大きさに戻す"),
        ]), ("文字入力", [
            Item(gesture: "キーボードの上のバー", action: "左右にスワイプして矢印・英数・かなを表示。⇥ は Tab。右端のボタンで閉じる"),
            Item(gesture: "編集", action: "コピー・ペースト・検索・やり直しなどを接続先で実行"),
            Item(gesture: "編集 → 端末で入力", action: "日本語や絵文字を端末で入力し、「挿入」でまとめて送る。キャンセルすると送らない"),
        ])] + (isWindows ? Self.windowsSections : Self.macSections)
    }

    private static let macSections: [(title: String, items: [Item])] = [
        ("指", [
            Item(gesture: "2 回続けてタップ", action: "ダブルクリック"),
            Item(gesture: "2 本指で動かす", action: "スクロール (指を離すと止まる)"),
            Item(gesture: "長押ししてから動かす", action: "ドラッグ"),
            Item(gesture: "長押しして離す・2 本指で短くタップ", action: "右クリック"),
            Item(gesture: "2 本指で広げる・縮める", action: "iPad の上で拡大・縮小 (5 倍まで。縮めきると等倍)"),
            Item(gesture: "3 本指で左右にスワイプ", action: "操作スペースの切り替え (左へスワイプすると右の操作スペースへ)"),
            Item(gesture: "3 本指で上へスワイプ", action: "Mission Control"),
            Item(gesture: "3 本指で下へスワイプ", action: "アプリケーションウインドウ"),
            Item(gesture: "画面の下端から上へスワイプ", action: "Dock を表示 (Dock が別のディスプレイにあれば、そのディスプレイに切り替え)"),
        ]),
        ("トラックパッド・マウス・Apple Pencil", [
            Item(gesture: "クリック", action: "そのままクリック (副ボタンは右クリック)"),
            Item(gesture: "Apple Pencil で触れる・触れたまま動かす", action: "クリック・そのままドラッグ"),
            Item(gesture: "ホバー", action: "カーソル移動"),
        ]),
        ("キーボード", [
            Item(gesture: "ハードウェアキーボード", action: "そのままキー入力 (長押しでキーリピート。⌘ を押しながらタップで ⌘クリック)"),
            Item(gesture: "⌘Space・⌘N・⌘O・⌘R・⌘M・⌘H・⌘Q", action: "iPadOS が受け取ってしまうので、「…」の「Mac のショートカット」から送る"),
            Item(gesture: "キーボード上部のバーの ⌃ ⌥ ⌘ ⇧", action: "次の 1 回だけ有効。2 回続けて押すとロック"),
            Item(gesture: "キーボード上部のバーの英数・かな", action: "Mac の入力モードを切り替える。現在の入力モードが青く表示される"),
            Item(gesture: "キーボード上部のバーのペースト", action: "iPad でコピーしたテキストを Mac の入力欄に貼り付ける"),
        ]),
        ("画面の隅のボタン", [
            Item(gesture: "Enter", action: "Mac の Return キー"),
            Item(gesture: "マイク", action: "Mac の Typeless で音声入力を開始・終了"),
            Item(gesture: "アプリ切替", action: "⌘Tab。タップごとに次のアプリへ進み、1 秒で確定"),
            Item(gesture: "パネルをドラッグ", action: "好きな隅へ移動"),
        ]),
        ("「…」メニュー", [
            Item(gesture: "表示するディスプレイ", action: "Mac にディスプレイが 2 台以上あるとき、iPad に表示するディスプレイを選ぶ"),
            Item(gesture: "最前面のウィンドウを移動", action: "最前面のウィンドウを選んだディスプレイへ移動し、そのディスプレイを表示"),
            Item(gesture: "Mac のサウンドを iPad で再生", action: "Mac のサウンドを iPad で再生 (その間 Mac のスピーカーからは再生されない)"),
            Item(gesture: "Mac のショートカット", action: "iPadOS が受け取ってしまうショートカットを Mac へ送る"),
            Item(gesture: "接続状況", action: "映像の画質・フレームレート・遅延を確認 (動作が重いときに)"),
            Item(gesture: "切断", action: "Mac との接続を切断して、Mac の一覧に戻る"),
        ]),
    ]

    private static let windowsSections: [(title: String, items: [Item])] = [
        ("指", [
            Item(gesture: "2 回続けてタップ", action: "ダブルクリック"),
            Item(gesture: "2 本指で動かす", action: "スクロール (指を離すと止まる)"),
            Item(gesture: "長押ししてから動かす", action: "ドラッグ"),
            Item(gesture: "長押しして離す・2 本指で短くタップ", action: "右クリック"),
            Item(gesture: "2 本指で広げる・縮める", action: "iPad の上で拡大・縮小 (5 倍まで。縮めきると等倍)"),
            Item(gesture: "3 本指で左右にスワイプ", action: "仮想デスクトップの切り替え (左へスワイプすると右のデスクトップへ)"),
            Item(gesture: "3 本指で上へスワイプ", action: "タスクビュー (Win+Tab)"),
            Item(gesture: "3 本指で下へスワイプ", action: "デスクトップの表示 (Win+D)"),
            Item(gesture: "画面の下端から上へスワイプ", action: "スタートメニューを開く"),
        ]),
        ("トラックパッド・マウス・Apple Pencil", [
            Item(gesture: "クリック", action: "そのままクリック (副ボタンは右クリック)"),
            Item(gesture: "Apple Pencil で触れる・触れたまま動かす", action: "クリック・そのままドラッグ"),
            Item(gesture: "ホバー", action: "カーソル移動"),
        ]),
        ("キーボード", [
            Item(gesture: "ハードウェアキーボード", action: "そのままキー入力 (長押しでキーリピート。⌘ は Ctrl として送るので、⌘C・⌘V・⌘Z がそのまま使える)"),
            Item(gesture: "キーボード上部のバーの Ctrl・Alt・Win・Shift", action: "次の 1 回だけ有効。2 回続けて押すとロック"),
            Item(gesture: "キーボード上部のバーの英数・かな", action: "IME の切・入を切り替える。現在の状態が青く表示される"),
            Item(gesture: "キーボード上部のバーのペースト", action: "iPad でコピーしたテキストを PC の入力欄に貼り付ける"),
        ]),
        ("画面の隅のボタン", [
            Item(gesture: "Enter", action: "PC の Enter キー"),
            Item(gesture: "アプリ切替", action: "Alt+Tab。タップごとに次のアプリへ進み、1 秒で確定"),
            Item(gesture: "パネルをドラッグ", action: "好きな隅へ移動"),
        ]),
        ("「…」メニュー", [
            Item(gesture: "表示するディスプレイ", action: "PC にディスプレイが 2 台以上あるとき、iPad に表示するディスプレイを選ぶ"),
            Item(gesture: "最前面のウィンドウを移動", action: "最前面のウィンドウを選んだディスプレイへ移動し、そのディスプレイを表示"),
            Item(gesture: "Windows のショートカット", action: "スタート・Win+E・Win+D・Win+Tab・スクリーンショットを送る"),
            Item(gesture: "接続状況", action: "映像の画質・フレームレート・遅延を確認 (動作が重いときに)"),
            Item(gesture: "切断", action: "PC との接続を切断して、接続先の一覧に戻る"),
        ]),
    ]

    var body: some View {
        NavigationStack {
            List {
                ForEach(sections, id: \.title) { section in
                    Section(section.title) {
                        ForEach(section.items) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.gesture).font(.headline)
                                Text(item.action).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
            }
            .navigationTitle("操作一覧")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
    }
}
