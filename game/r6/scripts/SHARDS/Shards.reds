// SHARDS: a music player tab on the Radioport / car radio list.
//
//   [1] / [3]  (LB / RB)   switch between RADIOPORT and SHARDS
//   W/S, arrows            move          A/D, left/right   switch tab (Liked Songs, Playlists, Search, Saved)
//   F / Enter              play          R                 pause / play
//   Tab                    next song     X                 previous song
//   Z                      repeat        U                 shuffle
//   - / =  (numpad - / +)  SHARDS volume
//   V                      save the playing song (in Saved: remove the selected one)
//   In SEARCH: F on the search line (or W at the top) to type, Enter to search, Esc to stop typing.
//
// Data comes from the SHARDS helper through the SHARDS CET script, which fills ShardsBridge and
// listens to ShardsBridge.Send(). Nothing here touches the pause menu or other menus.

// Everything below needs Codeware. When it isn't loaded (missing, or not updated yet after a game
// patch) SHARDS turns itself off instead of failing to compile, which would take every other
// redscript mod down with it.
@if(ModuleExists("Codeware.UI"))
import Codeware.UI.*

// ------------------------------------------------------------------------------------------------
// Bridge between this screen and the CET side (lives for the whole game session).
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
public class ShardsBridge extends ScriptableSystem {
    public let nowTitle: String;
    public let nowArtist: String;
    public let nowContext: String;
    public let nowStatus: String;
    public let nowPos: Float;
    public let nowDur: Float;
    public let nowPlaying: Bool;
    public let nowLoading: Bool;
    public let nowRepeat: Bool;
    public let nowSaved: Bool;
    public let nowLive: Bool;
    public let nowShuffle: Bool;
    public let nowSeq: Int32;
    public let nowAlbum: String;
    public let nowNext: String;
    public let artKey: String;
    public let artHex: String;
    public let artN: Int32;
    public let artSeq: Int32;
    public let volume: Int32;            // SHARDS volume in % (set from CET)
    public let volKnown: Bool;

    public let listKind: String;
    public let listTitle: String;
    public let listMessage: String;
    public let listOffset: Int32;
    public let listTotal: Int32;
    public let rowA: array<String>;
    public let rowB: array<String>;
    public let rowC: array<String>;
    public let rowD: array<String>;       // album
    public let rowE: array<String>;       // little cover, 8 x 8 hex colours
    public let listSeq: Int32;

    public let lastTab: Int32;           // 0 = Radioport, 1 = Shards (reopens where you left it)
    public let lastSection: Int32;
    public let panel: wref<ShardsPanel>;  // the screen currently open, if any
    public let typingEnd: Float;          // when typing a search last ended (game hotkeys stay off a moment longer)
    public let areaW: Float;              // size of the popup area SHARDS replaces (remembered so it can open straight away)
    public let areaH: Float;
    public let areaTop: Float;

    // ---- who is talking (for ducking SHARDS under dialogue) ----
    private let m_talkIds: array<CRUID>;
    private let m_talkKinds: array<Int32>;    // 3 = phone call, 2 = dialogue, 1 = background chatter
    private let m_talkEnds: array<Float>;
    private let m_cbShow: ref<CallbackHandle>;
    private let m_cbHide: ref<CallbackHandle>;
    private let m_cbHideData: ref<CallbackHandle>;
    private let m_talkReady: Bool;

    public func OnAttach() {
        GameInstance.GetCallbackSystem().RegisterCallback(n"Input/Key", this, n"OnKeyInput");
        this.EnsureTalkListeners();
    }

    public func OnDetach() {
        GameInstance.GetCallbackSystem().UnregisterCallback(n"Input/Key", this, n"OnKeyInput");
        if this.m_talkReady {
            let bb: ref<IBlackboard> = GameInstance.GetBlackboardSystem(this.GetGameInstance()).Get(GetAllBlackboardDefs().UIGameData);
            if IsDefined(bb) {
                bb.UnregisterListenerVariant(GetAllBlackboardDefs().UIGameData.ShowDialogLine, this.m_cbShow);
                bb.UnregisterListenerVariant(GetAllBlackboardDefs().UIGameData.HideDialogLine, this.m_cbHide);
                bb.UnregisterListenerVariant(GetAllBlackboardDefs().UIGameData.HideDialogLineByData, this.m_cbHideData);
            }
            this.m_talkReady = false;
        }
    }

    private func EnsureTalkListeners() {
        if this.m_talkReady {
            return;
        }
        let bb: ref<IBlackboard> = GameInstance.GetBlackboardSystem(this.GetGameInstance()).Get(GetAllBlackboardDefs().UIGameData);
        if !IsDefined(bb) {
            return;
        }
        this.m_cbShow = bb.RegisterListenerVariant(GetAllBlackboardDefs().UIGameData.ShowDialogLine, this, n"OnTalkShow");
        this.m_cbHide = bb.RegisterListenerVariant(GetAllBlackboardDefs().UIGameData.HideDialogLine, this, n"OnTalkHide");
        this.m_cbHideData = bb.RegisterListenerVariant(GetAllBlackboardDefs().UIGameData.HideDialogLineByData, this, n"OnTalkHideData");
        this.m_talkReady = true;
    }

    private func Now() -> Float {
        return EngineTime.ToFloat(GameInstance.GetEngineTime(this.GetGameInstance()));
    }

    private cb func OnTalkShow(value: Variant) -> Bool {
        let lines: array<scnDialogLineData> = FromVariant<array<scnDialogLineData>>(value);
        let now: Float = this.Now();
        for line in lines {
            let kind: Int32 = 0;
            switch line.type {
                case scnDialogLineType.Holocall:
                    kind = 3;
                    break;
                case scnDialogLineType.Regular:
                case scnDialogLineType.SceneComment:
                case scnDialogLineType.Invisible:
                case scnDialogLineType.OwnerlessRegular:
                case scnDialogLineType.AlwaysCinematicNoSpeaker:
                case scnDialogLineType.Narrator:
                    kind = 2;
                    break;
                case scnDialogLineType.OverHead:
                case scnDialogLineType.OverHeadAlwaysVisible:
                    kind = 1;
                    break;
                default:
                    kind = 0;      // radio DJ / TV: not someone talking to you
            }
            if kind > 0 {
                // lines normally get a hide event; the end time is only a safety net
                let len: Float = line.duration > 0.1 ? line.duration + 1.0 : 12.0;
                let at: Int32 = ArrayFindFirst(this.m_talkIds, line.id);
                if at >= 0 {
                    this.m_talkKinds[at] = kind;
                    this.m_talkEnds[at] = now + len;
                } else {
                    ArrayPush(this.m_talkIds, line.id);
                    ArrayPush(this.m_talkKinds, kind);
                    ArrayPush(this.m_talkEnds, now + len);
                }
            }
        }
        return true;
    }

    private func DropTalk(id: CRUID) {
        let at: Int32 = ArrayFindFirst(this.m_talkIds, id);
        if at >= 0 {
            ArrayErase(this.m_talkIds, at);
            ArrayErase(this.m_talkKinds, at);
            ArrayErase(this.m_talkEnds, at);
        }
    }

    private cb func OnTalkHide(value: Variant) -> Bool {
        let ids: array<CRUID> = FromVariant<array<CRUID>>(value);
        for id in ids {
            this.DropTalk(id);
        }
        return true;
    }

    private cb func OnTalkHideData(value: Variant) -> Bool {
        let lines: array<scnDialogLineData> = FromVariant<array<scnDialogLineData>>(value);
        for line in lines {
            this.DropTalk(line.id);
        }
        return true;
    }

    private func Player() -> ref<PlayerPuppet> {
        return GameInstance.GetPlayerSystem(this.GetGameInstance()).GetLocalPlayerMainGameObject() as PlayerPuppet;
    }

    // Club / bar with its own music (the game blocks the Radioport there with this tag).
    public func InClub() -> Bool {
        let p: ref<PlayerPuppet> = this.Player();
        return IsDefined(p) && StatusEffectSystem.ObjectHasStatusEffectWithTag(p, n"InDaClub");
    }

    // On a phone call.
    public func OnCall() -> Bool {
        let p: ref<PlayerPuppet> = this.Player();
        return IsDefined(p) && StatusEffectSystem.ObjectHasStatusEffectWithTag(p, n"PhoneCall");
    }

    // A street race is running (the game plays its own race music).
    public func InRace() -> Bool {
        let rs: ref<RacingSystem> = GameInstance.GetRacingSystem(this.GetGameInstance());
        return IsDefined(rs) && rs.IsRaceInProgress();
    }

    // In combat (the game plays its own combat music).
    public func InCombat() -> Bool {
        let p: ref<PlayerPuppet> = this.Player();
        if !IsDefined(p) {
            return false;
        }
        let bb: ref<IBlackboard> = p.GetPlayerStateMachineBlackboard();
        return IsDefined(bb) && bb.GetInt(GetAllBlackboardDefs().PlayerStateMachine.Combat) == EnumInt(gamePSMCombat.InCombat);
    }

    // Cinematic scene or scripted vehicle ride.
    public func InScene() -> Bool {
        let p: ref<PlayerPuppet> = this.Player();
        if !IsDefined(p) {
            return false;
        }
        if StatusEffectSystem.ObjectHasStatusEffectWithTag(p, n"VehicleScene") {
            return true;
        }
        let bb: ref<IBlackboard> = p.GetPlayerStateMachineBlackboard();
        if !IsDefined(bb) {
            return false;
        }
        let tier: Int32 = bb.GetInt(GetAllBlackboardDefs().PlayerStateMachine.HighLevel);
        let veh: Int32 = bb.GetInt(GetAllBlackboardDefs().PlayerStateMachine.Vehicle);
        return (tier >= 3 && tier <= 5) || veh == 7;
    }

    // Called from CET every few frames: 3 = phone call line, 2 = someone talking to/near V, 1 = chatter, 0 = quiet.
    public func TalkLevel() -> Int32 {
        this.EnsureTalkListeners();
        let now: Float = this.Now();
        let level: Int32 = 0;
        let i: Int32 = ArraySize(this.m_talkIds) - 1;
        while i >= 0 {
            if this.m_talkEnds[i] < now {
                ArrayErase(this.m_talkIds, i);
                ArrayErase(this.m_talkKinds, i);
                ArrayErase(this.m_talkEnds, i);
            } else {
                level = Max(level, this.m_talkKinds[i]);
            }
            i -= 1;
        }
        return level;
    }

    public func TypingEnded() {
        this.typingEnd = this.Now();
    }

    // True while typing a search (and for half a second after), so letters don't open the map, journal...
    public func HotkeysBlocked() -> Bool {
        if IsDefined(this.panel) && this.panel.IsTyping() {
            return true;
        }
        return this.typingEnd > 0.0 && this.Now() - this.typingEnd < 0.5;
    }

    private cb func OnKeyInput(evt: ref<KeyInputEvent>) {
        if !IsDefined(this.panel) {
            return;
        }
        if this.panel.IsTyping() {
            this.panel.HandleKey(evt);
        } else {
            if this.panel.IsLive() {
                this.panel.HandleVolumeKey(evt);
            }
        }
    }

    public func SetVolume(pct: Int32) {
        this.volume = pct;
        this.volKnown = true;
    }

    // ---- called from CET ----
    public func SetNow(title: String, artist: String, context: String, status: String, pos: Float, dur: Float,
                       playing: Bool, loading: Bool, repeatOne: Bool, saved: Bool, live: Bool, shuffle: Bool) {
        this.nowShuffle = shuffle;
        this.nowTitle = title;
        this.nowArtist = artist;
        this.nowContext = context;
        this.nowStatus = status;
        this.nowPos = pos;
        this.nowDur = dur;
        this.nowPlaying = playing;
        this.nowLoading = loading;
        this.nowRepeat = repeatOne;
        this.nowSaved = saved;
        this.nowLive = live;
        this.nowSeq += 1;
    }

    public func SetExtra(album: String, nextUp: String) {
        this.nowAlbum = album;
        this.nowNext = nextUp;
    }

    // Cover art as a grid of n x n colours, hex "rrggbb" per cell, row by row.
    public func SetArt(key: String, px: String, n: Int32) {
        this.artKey = key;
        this.artHex = px;
        this.artN = n;
        this.artSeq += 1;
    }

    public func BeginList(kind: String, title: String, message: String, offset: Int32, total: Int32) {
        this.listKind = kind;
        this.listTitle = title;
        this.listMessage = message;
        this.listOffset = offset;
        this.listTotal = total;
        ArrayClear(this.rowA);
        ArrayClear(this.rowB);
        ArrayClear(this.rowC);
        ArrayClear(this.rowD);
        ArrayClear(this.rowE);
    }

    public func AddRow(a: String, b: String, c: String) {
        ArrayPush(this.rowA, a);
        ArrayPush(this.rowB, b);
        ArrayPush(this.rowC, c);
        ArrayPush(this.rowD, "");
        ArrayPush(this.rowE, "");
    }

    // Album + little cover for the row just added.
    public func AddRowExtra(album: String, thumb: String) {
        let n: Int32 = ArraySize(this.rowD);
        if n > 0 {
            this.rowD[n - 1] = album;
            this.rowE[n - 1] = thumb;
        }
    }

    public func EndList() {
        this.listSeq += 1;
    }

    // ---- listened to by CET (empty on purpose) ----
    public func Send(op: String, arg: String, index: Int32) {}

    // ---- open SHARDS anywhere (missions and scenes block the radio key) ----
    public let popups: wref<PopupsManager>;
    public let unlockOff: Bool;   // set by CET when "Radio works everywhere" is off

    public static func Unlocked(game: GameInstance) -> Bool {
        let b: ref<ShardsBridge> = ShardsBridge.Get(game);
        return !IsDefined(b) || !b.unlockOff;
    }

    // Opens the radio popup on the SHARDS tab. Works where the game blocks the Radioport.
    public func OpenRadio() -> Bool {
        if !IsDefined(this.popups) {
            return false;
        }
        return this.popups.ShardsOpenRadio();
    }

    public static func Get(game: GameInstance) -> ref<ShardsBridge> {
        return GameInstance.GetScriptableSystemsContainer(game).Get(n"ShardsBridge") as ShardsBridge;
    }
}

// ------------------------------------------------------------------------------------------------
// Small helpers
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
public abstract class ShardsUtil {
    public static func Font() -> String {
        return "base\\gameplay\\gui\\fonts\\raj\\raj.inkfontfamily";
    }

    public static func Text(parent: ref<inkCompoundWidget>, size: Int32, color: CName, opacity: Float) -> ref<inkText> {
        let t: ref<inkText> = new inkText();
        t.SetFontFamily(ShardsUtil.Font());
        t.SetFontStyle(n"Medium");
        t.SetFontSize(size);
        t.SetLetterCase(textLetterCase.UpperCase);
        t.SetStyle(r"base\\gameplay\\gui\\common\\main_colors.inkstyle");
        t.BindProperty(n"tintColor", color);
        t.SetOpacity(opacity);
        t.SetAnchor(inkEAnchor.TopLeft);
        t.Reparent(parent);
        return t;
    }

    public static func Rect(parent: ref<inkCompoundWidget>, color: CName, opacity: Float) -> ref<inkRectangle> {
        let r: ref<inkRectangle> = new inkRectangle();
        r.SetStyle(r"base\\gameplay\\gui\\common\\main_colors.inkstyle");
        r.BindProperty(n"tintColor", color);
        r.SetOpacity(opacity);
        r.SetAnchor(inkEAnchor.TopLeft);
        r.Reparent(parent);
        return r;
    }

    public static func Place(w: ref<inkWidget>, x: Float, y: Float, width: Float, height: Float) {
        w.SetMargin(inkMargin(x, y, 0.0, 0.0));
        w.SetSize(Vector2(width, height));
    }

    // Shorten text to fit `width` at font `size` (the game's own clipping made text vanish entirely).
    public static func Fit(s: String, width: Float, size: Int32) -> String {
        return ShardsUtil.FitAs(s, width, size, false);
    }

    // Same, for labels drawn in upper case.
    public static func FitU(s: String, width: Float, size: Int32) -> String {
        return ShardsUtil.FitAs(s, width, size, true);
    }

    public static func FitAs(s: String, width: Float, size: Int32, upper: Bool) -> String {
        if ShardsUtil.TextWidth(s, size, upper) <= width {
            return s;
        }
        // UTF8 versions count letters, not bytes: cutting "Beyoncé" or a Japanese title by bytes left
        // half a letter (garbage) at the end.
        let t: String = upper ? StrUpper(s) : s;
        let room: Float = width - ShardsUtil.TextWidth("...", size, false);
        let used: Float = 0.0;
        let n: Int32 = UTF8StrLen(t);
        let i: Int32 = 0;
        while i < n {
            used += ShardsUtil.CharW(UTF8StrMid(t, i, 1)) * Cast<Float>(size) * 1.14;
            if used > room {
                break;
            }
            i += 1;
        }
        return UTF8StrLeft(s, Max(1, i)) + "...";
    }

    // Width of one character of the game font (Rajdhani), as a fraction of the font size.
    public static func CharW(c: String) -> Float {
        let bytes: Int32 = StrLen(c);
        if bytes >= 3 {
            return 0.95;            // Japanese, Chinese, Korean, symbols: about a full square each
        }
        if bytes == 2 {
            return 0.46;            // accented Latin, Cyrillic, Greek
        }
        if Equals(c, " ") || StrFindFirst("iIl1|!.,:;'[]()", c) >= 0 {
            return 0.23;
        }
        if Equals(c, "M") || Equals(c, "W") {
            return 0.62;
        }
        if Equals(c, "m") || Equals(c, "w") {
            return 0.58;
        }
        if StrFindFirst("0123456789", c) >= 0 {
            return 0.44;
        }
        if Equals(c, "-") || Equals(c, "/") {
            return 0.3;
        }
        if !Equals(StrUpper(c), StrLower(c)) {
            return Equals(c, StrUpper(c)) ? 0.46 : 0.40;
        }
        return 0.45;
    }

    public static func TextWidth(s: String, size: Int32, upper: Bool) -> Float {
        let t: String = upper ? StrUpper(s) : s;
        let w: Float = 0.0;
        let n: Int32 = UTF8StrLen(t);
        let i: Int32 = 0;
        while i < n {
            w += ShardsUtil.CharW(UTF8StrMid(t, i, 1));
            i += 1;
        }
        return w * Cast<Float>(size) * 1.14;   // the game draws the font about 11% wider than its size says
    }

    public static func IconPlay() -> array<String> {
        return ["#......", "###....", "#####..", "#######", "#####..", "###....", "#......"];
    }

    public static func IconPause() -> array<String> {
        return ["##..##", "##..##", "##..##", "##..##", "##..##", "##..##", "##..##"];
    }

    public static func IconNext() -> array<String> {
        return ["#...#", "##..#", "###.#", "#####", "###.#", "##..#", "#...#"];
    }

    public static func IconPrev() -> array<String> {
        return ["#...#", "#..##", "#.###", "#####", "#.###", "#..##", "#...#"];
    }

    public static func IconShuffle() -> array<String> {
        return [".......#.", "##...####", "..#.#..#.", "...#.....", "..#.#..#.", "##...####", ".......#."];
    }

    public static func IconRepeat() -> array<String> {
        return ["......#..", ".#######.", "#.....#.#", "#.......#", "#.#.....#", ".#######.", "..#......"];
    }

    public static func HexDigit(s: String, i: Int32) -> Int32 {
        return Max(0, StrFindFirst("0123456789abcdef", StrMid(s, i, 1)));
    }

    public static func HexByte(s: String, i: Int32) -> Int32 {
        return ShardsUtil.HexDigit(s, i) * 16 + ShardsUtil.HexDigit(s, i + 1);
    }

    // Song titles / artists keep their real capitalisation (labels stay upper case like the game).
    public static func Plain(t: ref<inkText>) {
        t.SetLetterCase(textLetterCase.OriginalCase);
    }

    public static func Time(sec: Float) -> String {
        let s: Int32 = Max(0, Cast<Int32>(sec));
        let r: Int32 = s % 60;
        return IntToString(s / 60) + ":" + (r < 10 ? "0" : "") + IntToString(r);
    }

    // The child of `area` that contains `w` (or null).
    public static func Branch(area: wref<inkCompoundWidget>, w: wref<inkWidget>) -> wref<inkWidget> {
        let cur: wref<inkWidget> = w;
        let guard: Int32 = 0;
        while IsDefined(cur) && guard < 40 {
            let parent: wref<inkWidget> = cur.GetParentWidget();
            if !IsDefined(parent) {
                return null;
            }
            if Equals(parent, area) {
                return cur;
            }
            cur = parent;
            guard += 1;
        }
        return null;
    }

    public static func CommonAncestor(a: wref<inkWidget>, b: wref<inkWidget>) -> wref<inkCompoundWidget> {
        let chain: array<wref<inkWidget>>;
        let cur: wref<inkWidget> = a;
        while IsDefined(cur) && ArraySize(chain) < 40 {
            ArrayPush(chain, cur);
            cur = cur.GetParentWidget();
        }
        cur = b;
        let guard: Int32 = 0;
        while IsDefined(cur) && guard < 40 {
            for c in chain {
                if Equals(c, cur) {
                    return cur as inkCompoundWidget;
                }
            }
            cur = cur.GetParentWidget();
            guard += 1;
        }
        return null;
    }

    public static func IsInside(w: wref<inkWidget>, container: wref<inkWidget>) -> Bool {
        let cur: wref<inkWidget> = w;
        let guard: Int32 = 0;
        while IsDefined(cur) && guard < 40 {
            if Equals(cur, container) {
                return true;
            }
            cur = cur.GetParentWidget();
            guard += 1;
        }
        return false;
    }

    // Finds the window title ("RADIOPORT" / car radio title): a text containing "RADIO" outside the station list.
    public static func FindHeader(w: wref<inkWidget>, list: wref<inkWidget>, track: wref<inkWidget>, depth: Int32) -> wref<inkText> {
        if !IsDefined(w) || depth > 14 || Equals(w, list) || Equals(w, track) {
            return null;
        }
        let t: wref<inkText> = w as inkText;
        if IsDefined(t) {
            let s: String = t.GetText();
            if Equals(t.GetName(), n"RadioportTitle") || StrContains(StrUpper(s), "RADIO") || StrContains(StrUpper(GetLocalizedText(s)), "RADIO") {
                return t;
            }
            return null;
        }
        let c: wref<inkCompoundWidget> = w as inkCompoundWidget;
        if IsDefined(c) {
            let i: Int32 = 0;
            let n: Int32 = c.GetNumChildren();
            while i < n {
                let found: wref<inkText> = ShardsUtil.FindHeader(c.GetWidgetByIndex(i), list, track, depth + 1);
                if IsDefined(found) {
                    return found;
                }
                i += 1;
            }
        }
        return null;
    }

    public static func ChildIndex(parent: wref<inkCompoundWidget>, child: wref<inkWidget>) -> Int32 {
        let i: Int32 = 0;
        let n: Int32 = parent.GetNumChildren();
        while i < n {
            if Equals(parent.GetWidgetByIndex(i), child) {
                return i;
            }
            i += 1;
        }
        return -1;
    }

    public static func Height(w: wref<inkWidget>) -> Float {
        let a: Vector2 = w.GetSize();
        let b: Vector2 = w.GetDesiredSize();
        return MaxF(a.Y, b.Y);
    }

    public static func Width(w: wref<inkWidget>) -> Float {
        let a: Vector2 = w.GetSize();
        let b: Vector2 = w.GetDesiredSize();
        return MaxF(a.X, b.X);
    }
}

// ------------------------------------------------------------------------------------------------
// One list row (two lines: title over artist, length on the right; animated bars on the playing song)
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
public class ShardsRow {
    public let root: ref<inkCanvas>;
    public let bg: ref<inkRectangle>;
    public let accent: ref<inkRectangle>;
    public let num: ref<inkText>;
    public let eq: array<ref<inkRectangle>>;
    public let title: ref<inkText>;
    public let artist: ref<inkText>;
    public let meta: ref<inkText>;
    public let album: ref<inkText>;
    public let tile: ref<inkRectangle>;
    public let tileText: ref<inkText>;
    public let thumb: ref<inkCanvas>;
    public let px: array<ref<inkRectangle>>;
    public let thumbHex: String;
    public let playing: Bool;
}

// One transport button (Shuffle / Prev / Play / Next / Repeat)
@if(ModuleExists("Codeware.UI"))
public class ShardsButton {
    public let bg: ref<inkRectangle>;
    public let key: ref<inkText>;
    public let px: array<ref<inkRectangle>>;     // the pixel-art icon
    public let alt: array<ref<inkRectangle>>;    // second icon (pause, on the play button)
    public let dot: ref<inkRectangle>;           // "on" dot under shuffle / repeat
    public let x: Float;
    public let w: Float;
    public let y: Float;
}

// ------------------------------------------------------------------------------------------------
// The SHARDS screen
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
public class ShardsPanel extends inkCustomController {
    private let m_root: ref<inkCanvas>;
    private let m_owner: wref<inkGameController>;
    private let m_bridge: wref<ShardsBridge>;
    private let m_built: Bool;
    private let m_w: Float;
    private let m_h: Float;
    private let m_f: Int32;
    private let m_fs: Int32;
    private let m_ft: Int32;

    // now playing
    private let m_eq: array<ref<inkRectangle>>;
    private let m_eqLevel: array<Float>;
    private let m_eqX: array<Float>;
    private let m_eqBottom: Float;
    private let m_eqMax: Float;
    private let m_eqW: Float;
    private let m_artBox: ref<inkCanvas>;
    private let m_px: array<ref<inkRectangle>>;
    private let m_artGrid: Int32;
    private let m_artSeen: Int32;
    private let m_hasArt: Bool;
    private let m_artX: Float;
    private let m_artY: Float;
    private let m_art: Float;
    private let m_scan: ref<inkRectangle>;
    private let m_scanY: Float;
    private let m_beq: array<ref<inkRectangle>>;
    private let m_beqLevel: array<Float>;
    private let m_beqX: array<Float>;
    private let m_beqBottom: Float;
    private let m_beqMax: Float;
    private let m_album: ref<inkText>;
    private let m_next: ref<inkText>;
    private let m_nowLabel: ref<inkText>;
    private let m_title: ref<inkText>;
    private let m_artist: ref<inkText>;
    private let m_badge: ref<inkText>;
    private let m_textW: Float;
    private let m_barBg: ref<inkRectangle>;
    private let m_barFill: ref<inkRectangle>;
    private let m_knob: ref<inkRectangle>;
    private let m_barX: Float;
    private let m_barY: Float;
    private let m_barWidth: Float;
    private let m_knobSize: Float;
    private let m_timeL: ref<inkText>;
    private let m_timeR: ref<inkText>;
    private let m_btns: array<ref<ShardsButton>>;

    // tabs + list
    private let m_tabs: array<ref<inkText>>;
    private let m_tabX: array<Float>;
    private let m_tabW: array<Float>;
    private let m_tabLine: ref<inkRectangle>;
    private let m_tabY: Float;
    private let m_line: ref<inkText>;
    private let m_lineBg: ref<inkRectangle>;
    private let m_lineW: Float;
    private let m_rows: array<ref<ShardsRow>>;
    private let m_rowH: Float;
    private let m_rowTextW: Float;
    private let m_rowTextX: Float;
    private let m_rowWideW: Float;
    private let m_albumX: Float;
    private let m_albumW: Float;
    private let m_tileX: Float;
    private let m_tileS: Float;
    private let m_message: ref<inkText>;
    private let m_hints: ref<inkText>;
    private let m_hintsW: Float;
    private let m_volSeg: array<ref<inkRectangle>>;
    private let m_volText: ref<inkText>;
    private let m_volShown: Int32;

    private let m_tick: ref<inkAnimProxy>;
    private let m_nowSeen: Int32;
    private let m_listSeen: Int32;
    private let m_pos: Float;

    private let m_section: Int32;      // 0 liked, 1 playlists, 2 search, 3 saved, 4 settings
    private let m_sel: Int32;          // selected row (absolute index in the list); -1 = search line
    private let m_top: Int32;          // first visible row
    private let m_pageAsked: Int32;
    private let m_listKey: String;
    private let m_typing: Bool;
    private let m_query: String;
    private let m_waiting: Bool;
    private let m_guard: Int32;        // ticks during which popup shortcuts are ignored (after Enter/Esc while typing)
    private let m_keyGuard: Int32;     // ticks during which typed keys are ignored (the F that started typing)

    public static func Create(owner: ref<inkGameController>, fontSize: Int32) -> ref<ShardsPanel> {
        let self: ref<ShardsPanel> = new ShardsPanel();
        self.m_owner = owner;
        self.m_f = fontSize > 10 ? fontSize : 38;
        self.CreateInstance();
        return self;
    }

    protected cb func OnCreate() {
        let root: ref<inkCanvas> = new inkCanvas();
        root.SetName(n"shards_panel");
        root.SetAnchor(inkEAnchor.TopLeft);
        root.SetInteractive(false);
        this.m_root = root;
        this.SetRootWidget(root);
    }

    public func IsTyping() -> Bool {
        return this.m_typing;
    }

    // True right after typing ends, so the Enter/Esc that ended it doesn't also play a song or close the popup.
    public func Guarded() -> Bool {
        return this.m_guard > 0;
    }

    public func Attach(bridge: ref<ShardsBridge>) {
        this.m_bridge = bridge;
        bridge.panel = this;
        this.m_section = Max(0, Min(4, bridge.lastSection));
        this.m_pageAsked = -1;
    }

    // Rough text width for the game font (used to centre / right-align without the game's clipping).
    private func TextW(s: String, size: Int32) -> Float {
        return ShardsUtil.TextWidth(s, size, true);
    }

    // Draw a pixel pattern ('#' = lit) centred on cx, cy; each run of pixels in a row is one rectangle.
    private func Icon(pat: array<String>, cx: Float, cy: Float, ps: Float) -> array<ref<inkRectangle>> {
        let out: array<ref<inkRectangle>>;
        let rows: Int32 = ArraySize(pat);
        let cols: Int32 = rows > 0 ? StrLen(pat[0]) : 0;
        let x0: Float = cx - Cast<Float>(cols) * ps * 0.5;
        let y0: Float = cy - Cast<Float>(rows) * ps * 0.5;
        let r: Int32 = 0;
        while r < rows {
            let c: Int32 = 0;
            while c < cols {
                if Equals(StrMid(pat[r], c, 1), "#") {
                    let start: Int32 = c;
                    while c < cols && Equals(StrMid(pat[r], c, 1), "#") {
                        c += 1;
                    }
                    let px: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.8);
                    ShardsUtil.Place(px, x0 + Cast<Float>(start) * ps, y0 + Cast<Float>(r) * ps, Cast<Float>(c - start) * ps, ps);
                    ArrayPush(out, px);
                } else {
                    c += 1;
                }
            }
            r += 1;
        }
        return out;
    }

    private func TintIcon(px: array<ref<inkRectangle>>, color: CName, opacity: Float) {
        for p in px {
            p.BindProperty(n"tintColor", color);
            p.SetOpacity(opacity);
        }
    }

    private func SetAt(t: ref<inkText>, s: String, x: Float, y: Float) {
        t.SetText(s);
        t.SetMargin(inkMargin(x, y, 0.0, 0.0));
    }

    // Build (or rebuild) every widget for a w x h area.
    public func Build(w: Float, h: Float) {
        if w < 200.0 || h < 200.0 {
            w = 1100.0;
            h = 1250.0;
        }
        if this.m_built && AbsF(w - this.m_w) < 1.0 && AbsF(h - this.m_h) < 1.0 {
            return;
        }
        this.m_w = w;
        this.m_h = h;
        this.m_root.RemoveAllChildren();
        ArrayClear(this.m_eq);
        ArrayClear(this.m_eqLevel);
        ArrayClear(this.m_eqX);
        ArrayClear(this.m_btns);
        ArrayClear(this.m_tabs);
        ArrayClear(this.m_tabX);
        ArrayClear(this.m_tabW);
        ArrayClear(this.m_rows);
        ArrayClear(this.m_px);
        ArrayClear(this.m_volSeg);
        ArrayClear(this.m_beq);
        ArrayClear(this.m_beqLevel);
        ArrayClear(this.m_beqX);
        this.m_artSeen = -1;
        this.m_root.SetSize(Vector2(w, h));

        let f: Float = Cast<Float>(this.m_f);
        this.m_fs = Cast<Int32>(f * 0.72);
        this.m_ft = Cast<Int32>(f * 1.35);
        let fs: Float = Cast<Float>(this.m_fs);
        let ft: Float = Cast<Float>(this.m_ft);
        let pad: Float = f * 0.55;
        let inner: Float = w - pad * 2.0;
        let y: Float = pad * 0.5;

        // ---- info column first (so the cover can be exactly as tall as the text beside it)
        let ly: Float = y;
        let labelY: Float = ly;
        ly += fs * 1.45;
        let titleY: Float = ly;
        ly += ft * 1.25;
        let artistY: Float = ly;
        ly += f * 1.2;
        let albumY: Float = ly;
        ly += fs * 1.55;
        let badgeY: Float = ly;
        ly += fs * 1.3;
        let art: Float = MaxF(f * 5.2, ly - y);
        this.m_art = art;

        // ---- cover: album art as a grid of tiny squares (a low-res holo screen), outlined frame
        let back: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.07);
        ShardsUtil.Place(back, pad, y, art, art);
        let edge: Float = 2.0;
        let e1: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.55);
        ShardsUtil.Place(e1, pad, y, art, edge);
        let e2: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.55);
        ShardsUtil.Place(e2, pad, y + art - edge, art, edge);
        let e3: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.55);
        ShardsUtil.Place(e3, pad, y, edge, art);
        let e4: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.55);
        ShardsUtil.Place(e4, pad + art - edge, y, edge, art);

        let grid: Int32 = 32;
        this.m_artGrid = grid;
        let inset: Float = 5.0;
        let cell: Float = (art - inset * 2.0) / Cast<Float>(grid);
        this.m_artX = pad + inset;
        this.m_artY = y + inset;
        this.m_artBox = new inkCanvas();
        this.m_artBox.SetAnchor(inkEAnchor.TopLeft);
        ShardsUtil.Place(this.m_artBox, this.m_artX, this.m_artY, art - inset * 2.0, art - inset * 2.0);
        this.m_artBox.Reparent(this.m_root);
        this.m_artBox.SetVisible(false);
        let gap: Float = cell > 5.0 ? 1.0 : 0.0;
        let i: Int32 = 0;
        while i < grid * grid {
            let px: ref<inkRectangle> = new inkRectangle();
            px.SetAnchor(inkEAnchor.TopLeft);
            ShardsUtil.Place(px, Cast<Float>(i % grid) * cell, Cast<Float>(i / grid) * cell, cell - gap, cell - gap);
            px.Reparent(this.m_artBox);
            ArrayPush(this.m_px, px);
            i += 1;
        }
        // a faint scan line that drifts down the cover while music plays
        this.m_scanY = 0.0;
        this.m_scan = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.0);
        ShardsUtil.Place(this.m_scan, this.m_artX, this.m_artY, art - inset * 2.0, 3.0);

        // corner accents
        let c1: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(c1, pad - 2.0, y - 2.0, f * 0.9, 4.0);
        let c2: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(c2, pad - 2.0, y - 2.0, 4.0, f * 0.9);
        let c3: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(c3, pad + art + 2.0 - f * 0.9, y + art - 2.0, f * 0.9, 4.0);
        let c4: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(c4, pad + art - 2.0, y + art + 2.0 - f * 0.9, 4.0, f * 0.9);

        // big equalizer: only shown while there is no cover image
        let bars: Int32 = 9;
        let span: Float = art - f * 1.1;
        let step: Float = span / Cast<Float>(bars);
        this.m_eqW = step * 0.55;
        this.m_eqBottom = y + art - f * 0.55;
        this.m_eqMax = art - f * 1.3;
        i = 0;
        while i < bars {
            let bx: Float = pad + f * 0.55 + Cast<Float>(i) * step;
            let bar: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.9);
            ShardsUtil.Place(bar, bx, this.m_eqBottom - 6.0, this.m_eqW, 6.0);
            ArrayPush(this.m_eq, bar);
            ArrayPush(this.m_eqLevel, 0.05);
            ArrayPush(this.m_eqX, bx);
            i += 1;
        }

        // ---- song info beside the cover
        let tx: Float = pad + art + f * 0.8;
        this.m_textW = w - pad - tx;
        this.m_nowLabel = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.85);
        ShardsUtil.Place(this.m_nowLabel, tx, labelY, this.m_textW, fs * 1.25);
        this.m_title = ShardsUtil.Text(this.m_root, this.m_ft, n"MainColors.Red", 1.0);
        this.m_title.SetFontStyle(n"Semi-Bold");
        ShardsUtil.Plain(this.m_title);
        ShardsUtil.Place(this.m_title, tx, titleY, this.m_textW, ft * 1.2);
        this.m_artist = ShardsUtil.Text(this.m_root, this.m_f, n"MainColors.Blue", 0.9);
        ShardsUtil.Plain(this.m_artist);
        ShardsUtil.Place(this.m_artist, tx, artistY, this.m_textW, f * 1.2);
        this.m_album = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.5);
        ShardsUtil.Plain(this.m_album);
        ShardsUtil.Place(this.m_album, tx, albumY, this.m_textW, fs * 1.25);
        // little equalizer + status, at the bottom of the column
        this.m_beqBottom = badgeY + fs * 1.0;
        this.m_beqMax = fs * 0.95;
        i = 0;
        while i < 4 {
            let bx2: Float = tx + Cast<Float>(i) * fs * 0.38;
            let bb: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
            ShardsUtil.Place(bb, bx2, this.m_beqBottom - 3.0, fs * 0.24, 3.0);
            ArrayPush(this.m_beq, bb);
            ArrayPush(this.m_beqLevel, 0.1);
            ArrayPush(this.m_beqX, bx2);
            i += 1;
        }
        this.m_badge = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(this.m_badge, tx + fs * 1.85, badgeY, this.m_textW - fs * 1.85, fs * 1.25);
        y += art + f * 0.8;

        // ---- progress bar with a knob; times at the ends and the next song in the middle
        this.m_barX = pad;
        this.m_barY = y;
        this.m_barWidth = inner;
        this.m_knobSize = f * 0.36;
        this.m_barBg = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.25);
        ShardsUtil.Place(this.m_barBg, pad, y, inner, 4.0);
        this.m_barFill = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(this.m_barFill, pad, y, 0.0, 4.0);
        this.m_knob = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(this.m_knob, pad - this.m_knobSize * 0.5, y + 2.0 - this.m_knobSize * 0.5, this.m_knobSize, this.m_knobSize);
        y += f * 0.45;
        this.m_timeL = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.7);
        ShardsUtil.Place(this.m_timeL, pad, y, inner * 0.2, fs * 1.25);
        this.m_timeR = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.7);
        ShardsUtil.Place(this.m_timeR, pad + inner * 0.8, y, inner * 0.2, fs * 1.25);
        this.m_next = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.55);
        ShardsUtil.Plain(this.m_next);
        ShardsUtil.Place(this.m_next, pad + inner * 0.2, y, inner * 0.6, fs * 1.25);
        y += fs * 1.75;

        // ---- transport, Spotify style:   shuffle   |<   [ > ]   >|   repeat   (pixel icons)
        let keys: array<String> = ["U", "X", "R", "Tab", "Z"];
        let cx: Float = pad + inner * 0.5;
        let offs: array<Float> = [-f * 5.2, -f * 2.6, 0.0, f * 2.6, f * 5.2];
        let boxW: Float = f * 2.3;
        let boxH: Float = f * 1.5;
        i = 0;
        while i < 5 {
            let b: ref<ShardsButton> = new ShardsButton();
            b.w = i == 2 ? boxW : f * 1.6;
            b.x = cx + offs[i] - b.w * 0.5;
            b.y = y;
            b.bg = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.0);
            ShardsUtil.Place(b.bg, b.x, y, b.w, boxH);
            let small: Bool = i == 0 || i == 4;
            let ps: Float = MaxF(2.0, f * (small ? 0.085 : 0.105));
            if i == 2 {
                // the play box: tinted block with a thin frame, like the cover
                let t1: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.8);
                ShardsUtil.Place(t1, b.x, y, b.w, 2.0);
                let t2: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.8);
                ShardsUtil.Place(t2, b.x, y + boxH - 2.0, b.w, 2.0);
                let t3: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.8);
                ShardsUtil.Place(t3, b.x, y, 2.0, boxH);
                let t4: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.8);
                ShardsUtil.Place(t4, b.x + b.w - 2.0, y, 2.0, boxH);
                b.px = this.Icon(ShardsUtil.IconPlay(), cx, y + boxH * 0.5, ps);
                b.alt = this.Icon(ShardsUtil.IconPause(), cx, y + boxH * 0.5, ps);
            } else {
                let pat: array<String>;
                if i == 0 { pat = ShardsUtil.IconShuffle(); }
                if i == 1 { pat = ShardsUtil.IconPrev(); }
                if i == 3 { pat = ShardsUtil.IconNext(); }
                if i == 4 { pat = ShardsUtil.IconRepeat(); }
                b.px = this.Icon(pat, cx + offs[i], y + boxH * 0.5, ps);
            }
            if small {
                b.dot = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.0);
                ShardsUtil.Place(b.dot, cx + offs[i] - ps * 0.75, y + boxH * 0.5 + ps * 5.0, ps * 1.5, ps * 1.5);
            }
            let ks: Int32 = Cast<Int32>(fs * 0.8);
            b.key = ShardsUtil.Text(this.m_root, ks, n"MainColors.Red", 0.35);
            ShardsUtil.Place(b.key, b.x, y, f * 3.0, fs * 1.1);
            this.SetAt(b.key, keys[i], cx + offs[i] - this.TextW(keys[i], ks) * 0.5, y + f * 1.65);
            ArrayPush(this.m_btns, b);
            i += 1;
        }
        y += f * 1.6 + fs * 1.4;

        let sep: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.3);
        ShardsUtil.Place(sep, pad, y, inner, 2.0);
        y += pad * 0.65;

        // ---- tabs, with an underline under the open one
        let keyA: ref<inkText> = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.8);
        ShardsUtil.Place(keyA, pad, y + f * 0.12, fs * 2.0, fs * 1.25);
        keyA.SetText("[A]");
        let x: Float = pad + fs * 2.2;
        let tabNames: array<String> = ["Liked Songs", "Playlists", "Search", "Saved", "Settings"];
        let tf: Int32 = Cast<Int32>(f * 0.86);
        let free: Float = inner - fs * 2.2 - this.TextW("[D]", this.m_fs);
        for tabName in tabNames {
            free -= this.TextW(tabName, tf);
        }
        let gap: Float = MinF(f * 1.1, free / Cast<Float>(ArraySize(tabNames)));
        for name in tabNames {
            let t: ref<inkText> = ShardsUtil.Text(this.m_root, tf, n"MainColors.Red", 0.55);
            let tw: Float = this.TextW(name, tf);
            ShardsUtil.Place(t, x, y, tw + f, f * 1.25);
            t.SetText(name);
            ArrayPush(this.m_tabs, t);
            ArrayPush(this.m_tabX, x);
            ArrayPush(this.m_tabW, tw);
            x += tw + gap;
        }
        let keyD: ref<inkText> = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.8);
        ShardsUtil.Place(keyD, x, y + f * 0.12, fs * 2.0, fs * 1.25);
        keyD.SetText("[D]");
        this.m_tabY = y + f * 1.3;
        this.m_tabLine = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
        ShardsUtil.Place(this.m_tabLine, pad, this.m_tabY, 10.0, 3.0);
        y += f * 1.8;

        // ---- list header (or the search box)
        this.m_lineW = inner - f * 0.6;
        this.m_lineBg = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 0.0);
        ShardsUtil.Place(this.m_lineBg, pad, y - f * 0.1, inner, f * 1.35);
        this.m_line = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.8);
        ShardsUtil.Place(this.m_line, pad + f * 0.3, y + f * 0.12, this.m_lineW, fs * 1.25);
        y += f * 1.5;

        // ---- song rows
        let footer: Float = fs * 2.4;
        this.m_rowH = f * 2.25;
        let rowH: Float = this.m_rowH;
        let count: Int32 = Max(3, Cast<Int32>((h - y - footer) / rowH));
        this.m_tileX = f * 1.95;
        this.m_tileS = rowH - f * 0.55;
        this.m_rowTextX = this.m_tileX + this.m_tileS + f * 0.55;
        this.m_albumX = inner * 0.6;
        this.m_albumW = inner * 0.26;
        this.m_rowTextW = this.m_albumX - this.m_rowTextX - f * 0.6;
        this.m_rowWideW = inner * 0.84 - this.m_rowTextX;
        let tn: Int32 = 8;
        let tc: Float = this.m_tileS / Cast<Float>(tn);
        i = 0;
        while i < count {
            let row: ref<ShardsRow> = new ShardsRow();
            row.root = new inkCanvas();
            row.root.SetAnchor(inkEAnchor.TopLeft);
            ShardsUtil.Place(row.root, pad, y + Cast<Float>(i) * rowH, inner, rowH);
            row.root.Reparent(this.m_root);
            row.bg = ShardsUtil.Rect(row.root, n"MainColors.Blue", 0.0);
            ShardsUtil.Place(row.bg, 0.0, 3.0, inner, rowH - 6.0);
            row.accent = ShardsUtil.Rect(row.root, n"MainColors.Blue", 0.0);
            ShardsUtil.Place(row.accent, 0.0, 3.0, 5.0, rowH - 6.0);
            row.num = ShardsUtil.Text(row.root, this.m_fs, n"MainColors.Red", 0.45);
            ShardsUtil.Place(row.num, f * 0.4, (rowH - fs * 1.2) * 0.5, f * 1.5, fs * 1.25);
            let j: Int32 = 0;
            while j < 3 {
                let eb: ref<inkRectangle> = ShardsUtil.Rect(row.root, n"MainColors.Blue", 0.0);
                ShardsUtil.Place(eb, f * 0.45 + Cast<Float>(j) * f * 0.32, rowH * 0.5, f * 0.2, 4.0);
                ArrayPush(row.eq, eb);
                j += 1;
            }
            // cover tile: a placeholder (first letter) until the little cover arrives
            let ty0: Float = (rowH - this.m_tileS) * 0.5;
            row.tile = ShardsUtil.Rect(row.root, n"MainColors.Blue", 0.12);
            ShardsUtil.Place(row.tile, this.m_tileX, ty0, this.m_tileS, this.m_tileS);
            row.tileText = ShardsUtil.Text(row.root, this.m_f, n"MainColors.Blue", 0.75);
            ShardsUtil.Place(row.tileText, this.m_tileX, ty0 + (this.m_tileS - f * 1.15) * 0.5, this.m_tileS, f * 1.2);
            row.thumb = new inkCanvas();
            row.thumb.SetAnchor(inkEAnchor.TopLeft);
            ShardsUtil.Place(row.thumb, this.m_tileX, ty0, this.m_tileS, this.m_tileS);
            row.thumb.Reparent(row.root);
            row.thumb.SetVisible(false);
            j = 0;
            while j < tn * tn {
                let px: ref<inkRectangle> = new inkRectangle();
                px.SetAnchor(inkEAnchor.TopLeft);
                ShardsUtil.Place(px, Cast<Float>(j % tn) * tc, Cast<Float>(j / tn) * tc, tc + 0.5, tc + 0.5);
                px.Reparent(row.thumb);
                ArrayPush(row.px, px);
                j += 1;
            }
            row.title = ShardsUtil.Text(row.root, this.m_f, n"MainColors.Red", 1.0);
            ShardsUtil.Plain(row.title);
            ShardsUtil.Place(row.title, this.m_rowTextX, (rowH - f * 1.12 - fs * 1.2) * 0.5, this.m_rowTextW, f * 1.2);
            row.artist = ShardsUtil.Text(row.root, this.m_fs, n"MainColors.Red", 0.55);
            ShardsUtil.Plain(row.artist);
            ShardsUtil.Place(row.artist, this.m_rowTextX, (rowH - f * 1.12 - fs * 1.2) * 0.5 + f * 1.12, this.m_rowTextW, fs * 1.25);
            row.album = ShardsUtil.Text(row.root, this.m_fs, n"MainColors.Red", 0.5);
            ShardsUtil.Plain(row.album);
            ShardsUtil.Place(row.album, this.m_albumX, (rowH - fs * 1.2) * 0.5, this.m_albumW, fs * 1.25);
            row.meta = ShardsUtil.Text(row.root, this.m_fs, n"MainColors.Red", 0.55);
            ShardsUtil.Place(row.meta, inner * 0.86, (rowH - fs * 1.2) * 0.5, inner * 0.14, fs * 1.25);
            ArrayPush(this.m_rows, row);
            i += 1;
        }

        this.m_message = ShardsUtil.Text(this.m_root, this.m_f, n"MainColors.Red", 0.6);
        ShardsUtil.Place(this.m_message, pad, y + f * 0.2, inner, f * 3.0);
        this.m_message.SetWrapping(true, inner);

        let sep2: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Red", 0.3);
        ShardsUtil.Place(sep2, pad, h - footer + fs * 0.35, inner, 2.0);
        this.m_hintsW = inner * 0.6;
        let hy: Float = h - footer + fs * 0.8;
        this.m_hints = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.85);
        ShardsUtil.Place(this.m_hints, pad, hy, this.m_hintsW, fs * 1.25);

        // ---- volume, bottom right:  VOL [-] |||||||||| [+] 80%
        let xEnd: Float = pad + inner;
        let pctX: Float = xEnd - this.TextW("100%", this.m_fs);
        this.m_volText = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.9);
        ShardsUtil.Place(this.m_volText, pctX, hy, xEnd - pctX + f, fs * 1.25);
        let plusX: Float = pctX - f * 0.35 - this.TextW("[+]", this.m_fs);
        let plus: ref<inkText> = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.5);
        ShardsUtil.Place(plus, plusX, hy, f * 1.5, fs * 1.25);
        plus.SetText("[+]");
        let segW: Float = f * 0.3;
        let segGap: Float = f * 0.1;
        let segX: Float = plusX - f * 0.25 - (segW * 10.0 + segGap * 9.0);
        let segH: Float = fs * 0.75;
        let segY: Float = hy + (fs * 1.2 - segH) * 0.5;
        i = 0;
        while i < 10 {
            let seg: ref<inkRectangle> = ShardsUtil.Rect(this.m_root, n"MainColors.Blue", 1.0);
            // segments grow a little taller to the right, like a volume ramp
            let sh: Float = segH * (0.45 + 0.055 * Cast<Float>(i));
            ShardsUtil.Place(seg, segX + Cast<Float>(i) * (segW + segGap), segY + segH - sh, segW, sh);
            ArrayPush(this.m_volSeg, seg);
            i += 1;
        }
        let minusX: Float = segX - f * 0.25 - this.TextW("[-]", this.m_fs);
        let minus: ref<inkText> = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Red", 0.5);
        ShardsUtil.Place(minus, minusX, hy, f * 1.5, fs * 1.25);
        minus.SetText("[-]");
        let volLabelX: Float = minusX - f * 0.3 - this.TextW("VOL", this.m_fs);
        let volLabel: ref<inkText> = ShardsUtil.Text(this.m_root, this.m_fs, n"MainColors.Blue", 0.7);
        ShardsUtil.Place(volLabel, volLabelX, hy, f * 2.0, fs * 1.25);
        volLabel.SetText("VOL");
        this.m_volShown = -1;
        this.m_hintsW = MaxF(inner * 0.4, volLabelX - pad - f * 0.6);
        ShardsUtil.Place(this.m_hints, pad, hy, this.m_hintsW, fs * 1.25);

        this.m_built = true;
        this.m_nowSeen = -1;
        this.m_listSeen = -1;
        this.RenderNow();
        this.RenderList();
        this.RenderChrome();
        this.RenderVolume();
    }

    private func VolumePct() -> Int32 {
        let b: ref<ShardsBridge> = this.m_bridge;
        return IsDefined(b) && b.volKnown ? b.volume : 100;
    }

    private func RenderVolume() {
        if !this.m_built || ArraySize(this.m_volSeg) == 0 {
            return;
        }
        let pct: Int32 = this.VolumePct();
        this.m_volShown = pct;
        let lit: Int32 = (pct + 5) / 10;
        let i: Int32 = 0;
        for seg in this.m_volSeg {
            let on: Bool = i < lit;
            seg.BindProperty(n"tintColor", on ? n"MainColors.Blue" : n"MainColors.Red");
            seg.SetOpacity(on ? 1.0 : 0.22);
            i += 1;
        }
        this.m_volText.SetText(IntToString(pct) + "%");
    }

    // Open and showing the SHARDS tab (not the Radioport tab).
    public func IsLive() -> Bool {
        return this.m_built && IsDefined(this.m_tick) && this.m_root.IsVisible();
    }

    // [-] / [=] (and numpad - / +): SHARDS volume in steps of 5%.
    public func HandleVolumeKey(evt: ref<KeyInputEvent>) {
        if !Equals(evt.GetAction(), EInputAction.IACT_Press) {
            return;
        }
        let code: Int32 = EnumInt(evt.GetKey());
        let step: Int32 = 0;
        if code == 189 || code == 109 {
            step = -5;
        } else {
            if code == 187 || code == 107 {
                step = 5;
            }
        }
        if step == 0 || !IsDefined(this.m_bridge) {
            return;
        }
        let v: Int32 = Max(0, Min(100, this.VolumePct() + step));
        this.m_bridge.SetVolume(v);
        this.RenderVolume();
        this.Send("volume", "", v);
        this.PlayNav();
    }

    public func Start() {
        if IsDefined(this.m_tick) {
            return;
        }
        let anim: ref<inkAnimTextValueProgress> = new inkAnimTextValueProgress();
        anim.SetStartProgress(0.0);
        anim.SetEndProgress(0.0);
        anim.SetDuration(0.1);
        let def: ref<inkAnimDef> = new inkAnimDef();
        def.AddInterpolator(anim);
        let opts: inkAnimOptions;
        opts.loopInfinite = true;
        opts.loopType = inkanimLoopType.Cycle;
        this.m_tick = this.m_root.PlayAnimationWithOptions(def, opts);
        this.m_tick.RegisterToCallback(inkanimEventType.OnStartLoop, this, n"OnTick");
    }

    public func Stop() {
        if IsDefined(this.m_tick) {
            this.m_tick.Stop();
            this.m_tick = null;
        }
        this.StopTyping();
    }

    public func Shown() {
        this.Start();
        if !this.m_built {
            return;
        }
        this.OpenSection(this.m_section, false);
        this.RenderNow();
        this.RenderChrome();
    }

    private func Audible() -> Bool {
        let b: ref<ShardsBridge> = this.m_bridge;
        return IsDefined(b) && b.nowPlaying && !b.nowLoading && b.nowLive;
    }

    protected cb func OnTick(anim: ref<inkAnimProxy>) -> Bool {
        if this.m_guard > 0 {
            this.m_guard -= 1;
        }
        if this.m_keyGuard > 0 {
            this.m_keyGuard -= 1;
        }
        if !IsDefined(this.m_bridge) || !this.m_built {
            return true;
        }
        if this.m_bridge.nowSeq != this.m_nowSeen {
            this.m_nowSeen = this.m_bridge.nowSeq;
            this.m_pos = this.m_bridge.nowPos;
            this.RenderNow();
            this.RenderList();          // moves the "playing" marker
        } else {
            if this.Audible() {
                this.m_pos = MinF(this.m_pos + 0.1, MaxF(this.m_bridge.nowDur, this.m_pos));
                this.RenderProgress();
            }
        }
        if this.VolumePct() != this.m_volShown {
            this.RenderVolume();
        }
        if this.m_bridge.artSeq != this.m_artSeen {
            this.PaintArt();
        }
        if this.m_bridge.listSeq != this.m_listSeen {
            this.m_listSeen = this.m_bridge.listSeq;
            this.OnListArrived();
        }
        this.AnimateBars();
        return true;
    }

    // The equalizer on the cover and the little bars on the playing row.
    private func AnimateBars() {
        let live: Bool = this.Audible();
        let k: Int32 = 0;
        while k < ArraySize(this.m_beq) {
            let t2: Float = live ? RandRangeF(0.15, 1.0) : 0.12;
            let l2: Float = this.m_beqLevel[k] * 0.4 + t2 * 0.6;
            this.m_beqLevel[k] = l2;
            let h2: Float = MaxF(3.0, this.m_beqMax * l2);
            ShardsUtil.Place(this.m_beq[k], this.m_beqX[k], this.m_beqBottom - h2, Cast<Float>(this.m_fs) * 0.24, h2);
            k += 1;
        }
        let box: Float = this.m_art - 10.0;
        if this.m_hasArt && live {
            this.m_scanY += box * 0.012;
            if this.m_scanY > box - 3.0 {
                this.m_scanY = 0.0;
            }
            this.m_scan.SetOpacity(0.35);
            this.m_scan.SetMargin(inkMargin(this.m_artX, this.m_artY + this.m_scanY, 0.0, 0.0));
        } else {
            this.m_scan.SetOpacity(0.0);
        }
        let i: Int32 = 0;
        let n: Int32 = this.m_hasArt ? 0 : ArraySize(this.m_eq);
        while i < n {
            let target: Float = live ? RandRangeF(0.12, 1.0) : 0.04;
            let lvl: Float = this.m_eqLevel[i] * 0.45 + target * 0.55;
            this.m_eqLevel[i] = lvl;
            let bh: Float = MaxF(4.0, this.m_eqMax * lvl);
            ShardsUtil.Place(this.m_eq[i], this.m_eqX[i], this.m_eqBottom - bh, this.m_eqW, bh);
            i += 1;
        }
        let f: Float = Cast<Float>(this.m_f);
        for row in this.m_rows {
            if row.playing {
                let j: Int32 = 0;
                while j < 3 {
                    let bh2: Float = live ? RandRangeF(0.2, 1.0) * f * 0.8 : f * 0.15;
                    ShardsUtil.Place(row.eq[j], f * 0.45 + Cast<Float>(j) * f * 0.32, this.m_rowH * 0.5 + f * 0.4 - bh2, f * 0.2, bh2);
                    j += 1;
                }
            }
        }
    }

    // Paint the cover from the bridge's colour grid (or fall back to the big equalizer).
    private func PaintArt() {
        let b: ref<ShardsBridge> = this.m_bridge;
        this.m_artSeen = b.artSeq;
        let cells: Int32 = ArraySize(this.m_px);
        let ok: Bool = b.artN == this.m_artGrid && cells == b.artN * b.artN && StrLen(b.artHex) >= cells * 6;
        this.m_hasArt = ok;
        this.m_artBox.SetVisible(ok);
        for bar in this.m_eq {
            bar.SetVisible(!ok);
        }
        if !ok {
            return;
        }
        let i: Int32 = 0;
        while i < cells {
            let o: Int32 = i * 6;
            let r: Float = Cast<Float>(ShardsUtil.HexByte(b.artHex, o)) / 255.0;
            let g: Float = Cast<Float>(ShardsUtil.HexByte(b.artHex, o + 2)) / 255.0;
            let bl: Float = Cast<Float>(ShardsUtil.HexByte(b.artHex, o + 4)) / 255.0;
            this.m_px[i].SetTintColor(HDRColor(r, g, bl, 1.0));
            i += 1;
        }
    }

    // ---------------------------------------------------------------- data in
    private func OnListArrived() {
        let b: ref<ShardsBridge> = this.m_bridge;
        let key: String = b.listKind + "|" + b.listTitle;
        if NotEquals(key, this.m_listKey) {
            this.m_listKey = key;
            this.m_sel = 0;
            this.m_top = 0;
        }
        this.m_waiting = false;
        this.m_pageAsked = -1;
        if this.m_sel >= b.listTotal {
            this.m_sel = Max(0, b.listTotal - 1);
        }
        this.RenderList();
        this.RenderChrome();
    }

    // ---------------------------------------------------------------- drawing
    private func RenderNow() {
        let b: ref<ShardsBridge> = this.m_bridge;
        if !this.m_built || !IsDefined(b) {
            return;
        }
        let ctx: String = StrLen(b.nowContext) > 0 ? b.nowContext : "SHARDS";
        this.m_nowLabel.SetText(ShardsUtil.FitU("Now playing  |  " + ctx, this.m_textW, this.m_fs));
        if StrLen(b.nowTitle) > 0 {
            this.m_title.SetText(ShardsUtil.Fit(b.nowTitle, this.m_textW, this.m_ft));
            this.m_artist.SetText(ShardsUtil.Fit(b.nowArtist, this.m_textW, this.m_f));
            this.m_album.SetText(ShardsUtil.Fit(b.nowAlbum, this.m_textW, this.m_fs));
        } else {
            this.m_title.SetText("Nothing playing");
            this.m_artist.SetText("Pick a song below");
            this.m_album.SetText("");
        }
        this.m_next.SetText(StrLen(b.nowNext) > 0 ? ShardsUtil.Fit("Next:  " + b.nowNext, this.m_barWidth * 0.6, this.m_fs) : "");
        let nw: Float = ShardsUtil.TextWidth(this.m_next.GetText(), this.m_fs, false);
        this.m_next.SetMargin(inkMargin(this.m_barX + (this.m_barWidth - nw) * 0.5, this.m_barY + Cast<Float>(this.m_f) * 0.45, 0.0, 0.0));
        this.m_artBox.SetOpacity(b.nowPlaying ? 1.0 : 0.6);
        let state: String;
        if StrLen(b.nowStatus) > 0 {
            state = b.nowStatus;
        } else if !b.nowLive {
            state = "Off air  -  pick a song to tune in";
        } else if b.nowLoading {
            state = "Loading...";
        } else if b.nowPlaying {
            state = "Playing";
        } else {
            state = "Paused";
        }
        if b.nowSaved {
            state += "   |   Saved";
        }
        this.m_badge.SetText(ShardsUtil.FitU(state, this.m_textW - Cast<Float>(this.m_fs) * 1.85, this.m_fs));

        // transport buttons: lit when on
        if ArraySize(this.m_btns) == 5 {
            this.LightButton(this.m_btns[0], b.nowShuffle);
            this.LightButton(this.m_btns[4], b.nowRepeat);
            this.TintIcon(this.m_btns[1].px, n"MainColors.Red", 0.85);
            this.TintIcon(this.m_btns[3].px, n"MainColors.Red", 0.85);
            let play: ref<ShardsButton> = this.m_btns[2];
            play.bg.SetOpacity(0.16);
            this.TintIcon(play.px, n"MainColors.Blue", b.nowPlaying ? 0.0 : 1.0);
            this.TintIcon(play.alt, n"MainColors.Blue", b.nowPlaying ? 1.0 : 0.0);
        }
        this.RenderProgress();
    }

    // Shuffle / repeat: dim red when off; cyan with a little dot underneath when on (like Spotify).
    private func LightButton(b: ref<ShardsButton>, on: Bool) {
        this.TintIcon(b.px, on ? n"MainColors.Blue" : n"MainColors.Red", on ? 1.0 : 0.45);
        if IsDefined(b.dot) {
            b.dot.SetOpacity(on ? 1.0 : 0.0);
        }
    }

    private func RenderProgress() {
        let b: ref<ShardsBridge> = this.m_bridge;
        if !this.m_built || !IsDefined(b) {
            return;
        }
        let frac: Float = b.nowDur > 0.5 ? ClampF(this.m_pos / b.nowDur, 0.0, 1.0) : 0.0;
        let fw: Float = this.m_barWidth * frac;
        ShardsUtil.Place(this.m_barFill, this.m_barX, this.m_barY, fw, 4.0);
        ShardsUtil.Place(this.m_knob, this.m_barX + fw - this.m_knobSize * 0.5, this.m_barY + 2.0 - this.m_knobSize * 0.5, this.m_knobSize, this.m_knobSize);
        let y: Float = this.m_barY + Cast<Float>(this.m_f) * 0.45;
        this.m_timeL.SetText(ShardsUtil.Time(this.m_pos));
        let total: String = ShardsUtil.Time(b.nowDur);
        this.SetAt(this.m_timeR, total, this.m_barX + this.m_barWidth - this.TextW(total, this.m_fs), y);
    }

    private func RenderChrome() {
        if !this.m_built {
            return;
        }
        let i: Int32 = 0;
        for t in this.m_tabs {
            let active: Bool = i == this.m_section;
            t.BindProperty(n"tintColor", active ? n"MainColors.Blue" : n"MainColors.Red");
            t.SetOpacity(active ? 1.0 : 0.5);
            if active {
                ShardsUtil.Place(this.m_tabLine, this.m_tabX[i], this.m_tabY, this.m_tabW[i], 3.0);
            }
            i += 1;
        }
        let b: ref<ShardsBridge> = this.m_bridge;
        let lineSelected: Bool = this.m_section == 2 && this.m_sel < 0;
        if this.m_section == 2 {
            let text: String;
            if this.m_typing {
                text = "Search:  " + this.m_query + "_";
            } else {
                text = StrLen(this.m_query) > 0 ? "Search:  " + this.m_query : "Search:  press F to type";
                if StrLen(this.m_query) == 0 && IsDefined(b) && Equals(b.listKind, "search") && StrLen(b.listTitle) > 0 {
                    text += "      |      " + b.listTitle;
                }
            }
            this.m_line.SetText(ShardsUtil.FitU(text, this.m_lineW, this.m_fs));
            this.m_line.SetOpacity(1.0);
            this.m_lineBg.SetOpacity(this.m_typing ? 0.22 : (lineSelected ? 0.14 : 0.06));
        } else if this.m_section == 4 {
            this.m_line.SetText("Settings   |   F to change");
            this.m_line.SetOpacity(0.7);
            this.m_lineBg.SetOpacity(0.0);
        } else {
            let title: String = IsDefined(b) && this.KindMatches(b.listKind) ? b.listTitle : "";
            let total: Int32 = IsDefined(b) ? b.listTotal : 0;
            let what: String = this.m_section == 1 && IsDefined(b) && Equals(b.listKind, "playlists") ? " playlist" : " song";
            if total != 1 {
                what += "s";
            }
            let inPlaylist: Bool = this.InPlaylist();
            if inPlaylist {
                title = "<  Playlists  >  " + title;
            }
            this.m_line.SetText(StrLen(title) > 0 ? ShardsUtil.FitU(title + "   |   " + IntToString(total) + what, this.m_lineW, this.m_fs) : "");
            this.m_line.SetOpacity(inPlaylist && this.m_sel < 0 ? 1.0 : 0.7);
            this.m_lineBg.SetOpacity(inPlaylist ? (this.m_sel < 0 ? 0.14 : 0.06) : 0.0);
        }
        let hints: String;
        if this.m_typing {
            hints = "Type to search  [Enter] Search  [Esc] Done";
        } else if this.InPlaylist() && this.m_sel < 0 {
            hints = "[F] Back to playlists  [W/S] Move  [1] Radio";
        } else if this.m_section == 4 {
            hints = "[F] Change  [W/S] Move  [1] Radio";
        } else if this.m_section == 3 {
            hints = "[F] Play  [V] Unsave  [W/S] Move  [1] Radio";
        } else {
            hints = "[F] Play  [V] Save  [W/S] Move  [1] Radio";
        }
        this.m_hints.SetText(ShardsUtil.FitU(hints, this.m_hintsW, this.m_fs));
    }

    private func RenderList() {
        if !this.m_built {
            return;
        }
        let b: ref<ShardsBridge> = this.m_bridge;
        let f: Float = Cast<Float>(this.m_f);
        let n: Int32 = ArraySize(this.m_rows);
        let total: Int32 = IsDefined(b) ? b.listTotal : 0;
        let kindOk: Bool = IsDefined(b) && this.KindMatches(b.listKind);
        if !kindOk {
            total = 0;
        }
        let showMessage: Bool = false;
        if this.m_waiting || !kindOk {
            this.m_message.SetText(this.m_section == 2 && StrLen(this.m_query) == 0 ? "Finding songs for you..." : "Loading...");
            showMessage = true;
        } else if total == 0 {
            let msg: String = StrLen(b.listMessage) > 0 ? b.listMessage : "Nothing here yet.";
            if this.m_section == 3 {
                msg = "No saved songs yet. Press [V] while a song plays to save it here.";
            }
            if this.m_section == 2 {
                msg = StrLen(this.m_query) > 0 ? "No results." : "Press F and type a song or artist.";
            }
            this.m_message.SetText(msg);
            showMessage = true;
        }
        this.m_message.SetVisible(showMessage);

        if this.m_sel >= 0 {
            if this.m_sel < this.m_top {
                this.m_top = this.m_sel;
            }
            if this.m_sel >= this.m_top + n {
                this.m_top = this.m_sel - n + 1;
            }
        }
        this.m_top = Max(0, this.m_top);
        let settings: Bool = IsDefined(b) && Equals(b.listKind, "settings");
        let songs: Bool = IsDefined(b) && !Equals(b.listKind, "playlists") && !settings;

        let i: Int32 = 0;
        while i < n {
            let row: ref<ShardsRow> = this.m_rows[i];
            let abs: Int32 = this.m_top + i;
            row.playing = false;
            if showMessage || abs >= total {
                row.root.SetVisible(false);
            } else {
                row.root.SetVisible(true);
                let local: Int32 = abs - b.listOffset;
                let title: String = "...";
                let artist: String = "";
                let meta: String = "";
                let album: String = "";
                let thumb: String = "";
                if local >= 0 && local < ArraySize(b.rowA) {
                    title = b.rowA[local];
                    artist = b.rowB[local];
                    meta = b.rowC[local];
                    if local < ArraySize(b.rowD) {
                        album = b.rowD[local];
                        thumb = b.rowE[local];
                    }
                } else {
                    this.AskPage(abs);
                }
                row.playing = songs && StrLen(b.nowTitle) > 0 && Equals(title, b.nowTitle) && Equals(artist, b.nowArtist);
                let textW: Float = (songs && StrLen(album) > 0) || settings ? this.m_rowTextW : this.m_rowWideW;
                // settings: the choice sits centred in a fixed column on the right  ("<   QUIET   >")
                let colW: Float = ShardsUtil.TextWidth("<   NO DIP   >", this.m_fs, false) * 1.02;
                if settings {
                    textW = (this.m_w - f * 1.1) - f * 0.5 - colW - f * 0.6 - this.m_rowTextX;
                }
                row.title.SetText(ShardsUtil.Fit(title, textW, this.m_f));
                row.artist.SetText(ShardsUtil.Fit(artist, textW, this.m_fs));
                let rowInner: Float = this.m_w - Cast<Float>(this.m_f) * 1.1;
                if settings {
                    // the choices, right-aligned:  DIP   [PAUSE]   IGNORE
                    let choiceW: Float = ShardsUtil.TextWidth(album, this.m_fs, false);
                    ShardsUtil.Place(row.album, rowInner - f * 0.5 - colW * 0.5 - choiceW * 0.5, (this.m_rowH - Cast<Float>(this.m_fs) * 1.2) * 0.5, choiceW + f, Cast<Float>(this.m_fs) * 1.25);
                    row.album.SetText(album);
                } else {
                    ShardsUtil.Place(row.album, this.m_albumX, (this.m_rowH - Cast<Float>(this.m_fs) * 1.2) * 0.5, this.m_albumW, Cast<Float>(this.m_fs) * 1.25);
                    row.album.SetText(songs ? ShardsUtil.Fit(album, this.m_albumW, this.m_fs) : "");
                }
                this.PaintThumb(row, thumb, title);
                // one-line rows (playlists) sit in the middle
                let ty: Float = StrLen(artist) > 0 ? (this.m_rowH - f * 1.12 - Cast<Float>(this.m_fs) * 1.2) * 0.5 : (this.m_rowH - f * 1.2) * 0.5;
                row.title.SetMargin(inkMargin(this.m_rowTextX, ty, 0.0, 0.0));
                this.SetAt(row.meta, meta, this.m_w - f * 1.1 - f * 0.4 - this.TextW(meta, this.m_fs), (this.m_rowH - Cast<Float>(this.m_fs) * 1.2) * 0.5);
                row.num.SetText(IntToString(abs + 1));
                row.num.SetVisible(!row.playing && !settings);
                for eb in row.eq {
                    eb.SetOpacity(row.playing ? 1.0 : 0.0);
                }
                let sel: Bool = abs == this.m_sel;
                row.bg.SetOpacity(sel ? 0.14 : (row.playing ? 0.05 : 0.0));
                row.accent.SetOpacity(sel ? 1.0 : 0.0);
                let hot: Bool = sel || row.playing;
                row.title.BindProperty(n"tintColor", hot ? n"MainColors.Blue" : n"MainColors.Red");
                row.artist.BindProperty(n"tintColor", hot ? n"MainColors.Blue" : n"MainColors.Red");
                row.thumb.SetOpacity(hot ? 1.0 : 0.85);
                row.album.BindProperty(n"tintColor", settings && sel ? n"MainColors.Blue" : n"MainColors.Red");
                row.album.SetOpacity(settings ? (sel ? 1.0 : 0.7) : 0.5);
            }
            i += 1;
        }
    }

    // Little cover on a row (8 x 8 colours), or a letter tile while it's missing.
    private func PaintThumb(row: ref<ShardsRow>, hex: String, title: String) {
        let cells: Int32 = ArraySize(row.px);
        let ok: Bool = cells > 0 && StrLen(hex) >= cells * 6;
        row.thumb.SetVisible(ok);
        row.tile.SetVisible(!ok);
        row.tileText.SetVisible(!ok);
        if !ok {
            row.thumbHex = "";
            let letter: String = UTF8StrUpper(UTF8StrLeft(title, 1));
            this.SetAt(row.tileText, letter, this.m_tileX + (this.m_tileS - this.TextW(letter, this.m_f)) * 0.5,
                       (this.m_rowH - this.m_tileS) * 0.5 + (this.m_tileS - Cast<Float>(this.m_f) * 1.15) * 0.5);
            return;
        }
        if Equals(hex, row.thumbHex) {
            return;
        }
        row.thumbHex = hex;
        let i: Int32 = 0;
        while i < cells {
            let o: Int32 = i * 6;
            let r: Float = Cast<Float>(ShardsUtil.HexByte(hex, o)) / 255.0;
            let g: Float = Cast<Float>(ShardsUtil.HexByte(hex, o + 2)) / 255.0;
            let bl: Float = Cast<Float>(ShardsUtil.HexByte(hex, o + 4)) / 255.0;
            row.px[i].SetTintColor(HDRColor(r, g, bl, 1.0));
            i += 1;
        }
    }

    // Inside one playlist: the line above the list doubles as a "back to playlists" row.
    private func InPlaylist() -> Bool {
        return this.m_section == 1 && IsDefined(this.m_bridge) && Equals(this.m_bridge.listKind, "playlist") && !this.m_waiting;
    }

    private func KindMatches(kind: String) -> Bool {
        switch this.m_section {
            case 0: return Equals(kind, "liked");
            case 1: return Equals(kind, "playlists") || Equals(kind, "playlist");
            case 2: return Equals(kind, "search");
            case 3: return Equals(kind, "saved");
            case 4: return Equals(kind, "settings");
        }
        return false;
    }

    private func AskPage(abs: Int32) {
        let offset: Int32 = Max(0, abs - 10);
        if this.m_pageAsked != offset {
            this.m_pageAsked = offset;
            this.Send("page", "", offset);
        }
    }

    // ---------------------------------------------------------------- input
    // Returns true when handled (the popup's own handling is skipped).
    public func HandleAction(name: CName, type: gameinputActionType, pad: Bool) -> Bool {
        let pressed: Bool = Equals(type, gameinputActionType.BUTTON_PRESSED);
        let held: Bool = pressed || Equals(type, gameinputActionType.REPEAT);
        switch name {
            case n"popup_moveUp":
            case n"popup_moveUp_left_stick_up":
                if held { this.Move(-1); }
                return true;
            case n"popup_moveDown":
            case n"popup_moveUp_left_stick_down":
                if held { this.Move(1); }
                return true;
            case n"radio_volume_down":
                if pressed { this.OpenSection((this.m_section + 4) % 5, true); }
                return true;
            case n"radio_volume_up":
                if pressed { this.OpenSection((this.m_section + 1) % 5, true); }
                return true;
            case n"proceed":
                if pressed { this.Activate(); }
                return true;
            case n"secondaryAction":
                if pressed { this.Send("toggle", "", 0); this.PlayNav(); }
                return true;
            case n"popup_goto":
                if pressed && !pad { this.Send("next", "", 0); this.PlayNav(); }
                return true;
            case n"mod_notification_confirm":
                if pressed && !pad { this.Send("prev", "", 0); this.PlayNav(); }
                return true;
            case n"right_trigger":
                if pressed { this.Send("next", "", 0); this.PlayNav(); }
                return true;
            case n"left_trigger":
                if pressed { this.Send("prev", "", 0); this.PlayNav(); }
                return true;
            case n"showAll":
                if pressed { this.Send("repeat", "", 0); this.PlayNav(); }
                return true;
            case n"context_help":
                if pressed { this.Send("shuffle", "", 0); this.PlayNav(); }
                return true;
            case n"call":
                if pressed && !pad { this.Save(); }
                return true;
        }
        return true;
    }

    public func HandleKey(evt: ref<KeyInputEvent>) {
        if !Equals(evt.GetAction(), EInputAction.IACT_Press) || this.m_keyGuard > 0 {
            return;
        }
        let key: EInputKey = evt.GetKey();
        let code: Int32 = EnumInt(key);
        if code == 13 {                       // Enter
            this.SubmitSearch();
            return;
        }
        if code == 27 {                       // Esc
            this.StopTyping();
            return;
        }
        if code == 8 {                        // Backspace
            if StrLen(this.m_query) > 0 {
                this.m_query = StrLeft(this.m_query, StrLen(this.m_query) - 1);
            }
            this.RenderChrome();
            return;
        }
        let ch: String = "";
        if code >= 65 && code <= 90 {
            ch = StrMid("abcdefghijklmnopqrstuvwxyz", code - 65, 1);
        } else if code >= 48 && code <= 57 {
            ch = StrMid("0123456789", code - 48, 1);
        } else if code >= 96 && code <= 105 {   // number pad
            ch = StrMid("0123456789", code - 96, 1);
        } else if code == 32 {
            ch = " ";
        } else if code == 189 || code == 109 {
            ch = "-";
        } else if code == 222 {
            ch = "'";
        } else if code == 190 || code == 110 {
            ch = ".";
        }
        if StrLen(ch) > 0 && StrLen(this.m_query) < 60 {
            this.m_query += ch;
            this.RenderChrome();
        }
    }

    private func Move(d: Int32) {
        let b: ref<ShardsBridge> = this.m_bridge;
        let total: Int32 = IsDefined(b) && this.KindMatches(b.listKind) ? b.listTotal : 0;
        let minSel: Int32 = this.m_section == 2 || this.InPlaylist() ? -1 : 0;
        let next: Int32 = this.m_sel + d;
        if next < minSel {
            next = minSel;
        }
        if next > total - 1 {
            next = Max(minSel, total - 1);
        }
        if next != this.m_sel {
            this.m_sel = next;
            this.PlayNav();
            this.RenderList();
            this.RenderChrome();
        }
    }

    private func Activate() {
        if this.m_section == 4 {
            if this.m_sel >= 0 {
                this.Send("setting", "", this.m_sel);
                this.PlayNav();
            }
            return;
        }
        if this.m_section == 2 && this.m_sel < 0 {
            this.StartTyping();
            return;
        }
        if this.m_section == 1 && this.m_sel < 0 {
            this.OpenSection(1, true);         // back to the playlist list
            return;
        }
        let b: ref<ShardsBridge> = this.m_bridge;
        if !IsDefined(b) || !this.KindMatches(b.listKind) || this.m_sel < 0 || this.m_sel >= b.listTotal {
            if this.m_section == 2 {
                this.StartTyping();
            }
            return;
        }
        if Equals(b.listKind, "playlists") {
            this.m_waiting = true;
            this.m_sel = 0;
            this.m_top = 0;
        }
        this.Send("pick", "", this.m_sel);
        this.PlayNav();
        this.RenderList();
    }

    private func Save() {
        if this.m_section == 4 {
            return;
        }
        // In SAVED, V removes the selected song; everywhere else it saves the song that's playing.
        if this.m_section == 3 && this.m_sel >= 0 {
            this.Send("save", "", this.m_sel);
        } else {
            this.Send("save", "", -1);
        }
        this.PlayNav();
    }

    private func OpenSection(section: Int32, sound: Bool) {
        this.StopTyping();
        this.m_section = section;
        if IsDefined(this.m_bridge) {
            this.m_bridge.lastSection = section;
        }
        this.m_sel = section == 2 ? -1 : 0;
        this.m_top = 0;
        this.m_listKey = "";
        this.m_pageAsked = -1;
        switch section {
            case 0: this.Send("open", "liked", 0); this.m_waiting = true; break;
            case 1: this.Send("open", "playlists", 0); this.m_waiting = true; break;
            case 2:
                // empty search = "For you" suggestions
                this.Send("search", this.m_query, 0);
                this.m_waiting = true;
                break;
            case 3: this.Send("open", "saved", 0); this.m_waiting = true; break;
            case 4: this.Send("open", "settings", 0); this.m_waiting = true; break;
        }
        if sound {
            this.PlayNav();
        }
        this.RenderList();
        this.RenderChrome();
    }

    private func StartTyping() {
        this.m_typing = true;
        this.m_keyGuard = 2;
        this.m_sel = -1;
        this.PlayNav();
        this.RenderChrome();
        this.RenderList();
    }

    public func StopTyping() {
        if this.m_typing {
            this.m_typing = false;
            this.m_guard = 3;
            if IsDefined(this.m_bridge) {
                this.m_bridge.TypingEnded();
            }
            this.RenderChrome();
        }
    }

    private func SubmitSearch() {
        this.m_typing = false;
        this.m_guard = 3;
        if IsDefined(this.m_bridge) {
            this.m_bridge.TypingEnded();
        }
        this.Send("search", this.m_query, 0);   // empty = back to "For you"
        this.m_waiting = true;
        this.m_sel = StrLen(this.m_query) > 0 ? 0 : -1;
        this.m_top = 0;
        this.m_listKey = "";
        this.RenderChrome();
        this.RenderList();
    }

    private func Send(op: String, arg: String, index: Int32) {
        if IsDefined(this.m_bridge) {
            this.m_bridge.Send(op, arg, index);
        }
    }

    private func PlayNav() {
        if IsDefined(this.m_owner) {
            this.m_owner.PlaySound(n"Holocall", n"Navigation");
        }
    }
}

// ------------------------------------------------------------------------------------------------
// Hooking SHARDS into the radio list popup (Radioport and car radio)
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shards: ref<ShardsPanel>;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsOn: Bool;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsArea: wref<inkCompoundWidget>;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsHidden: array<wref<inkWidget>>;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsHeader: wref<inkText>;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsHeaderText: String;

@if(ModuleExists("Codeware.UI"))
@addField(VehicleRadioPopupGameController)
private let m_shardsTag: wref<inkText>;

@if(ModuleExists("Codeware.UI"))
@wrapMethod(VehicleRadioPopupGameController)
protected cb func OnPlayerAttach(playerPuppet: ref<GameObject>) -> Bool {
    let result: Bool = wrappedMethod(playerPuppet);
    let pco: ref<GameObject> = this.GetPlayerControlledObject();
    pco.RegisterInputListener(this, n"prior_menu");
    pco.RegisterInputListener(this, n"next_menu");
    pco.RegisterInputListener(this, n"secondaryAction");
    pco.RegisterInputListener(this, n"popup_goto");
    pco.RegisterInputListener(this, n"mod_notification_confirm");
    pco.RegisterInputListener(this, n"showAll");
    pco.RegisterInputListener(this, n"call");
    pco.RegisterInputListener(this, n"left_trigger");
    pco.RegisterInputListener(this, n"right_trigger");
    pco.RegisterInputListener(this, n"context_help");
    this.ShardsSetup();
    return result;
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(VehicleRadioPopupGameController)
protected cb func OnShowAnimFinished(proxy: ref<inkAnimProxy>) -> Bool {
    let result: Bool = wrappedMethod(proxy);
    let bridge: ref<ShardsBridge> = ShardsBridge.Get(this.m_player.GetGame());
    if IsDefined(bridge) && bridge.lastTab == 1 {
        if this.m_shardsOn {
            this.ShardsFit();          // opened early with the remembered size: re-check it now
        } else {
            this.ShardsSwitchEx(true, false);
        }
        this.ShardsReveal();
    } else {
        if IsDefined(this.m_shards) {
            this.ShardsUpdateHeader();
        }
    }
    return result;
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(VehicleRadioPopupGameController)
protected cb func OnAction(action: ListenerAction, consumer: ListenerActionConsumer) -> Bool {
    if IsDefined(this.m_shards) {
        let name: CName = ListenerAction.GetName(action);
        let type: gameinputActionType = ListenerAction.GetType(action);
        if this.m_shards.IsTyping() || this.m_shards.Guarded() {
            return true;   // typing a search: no popup shortcuts (C would close it, A/D change volume...)
        }
        if Equals(type, gameinputActionType.BUTTON_PRESSED) {
            if Equals(name, n"next_menu") {
                this.ShardsSwitch(true);
                return true;
            }
            if Equals(name, n"prior_menu") {
                this.ShardsSwitch(false);
                return true;
            }
        }
        if this.m_shardsOn {
            if Equals(name, n"cancel") || Equals(name, n"OpenPauseMenu") || Equals(name, n"close_popup") {
                return wrappedMethod(action, consumer);
            }
            let pad: Bool = IsDefined(this.m_player) && this.m_player.PlayerLastUsedPad();
            return this.m_shards.HandleAction(name, type, pad);
        }
    }
    return wrappedMethod(action, consumer);
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(VehicleRadioPopupGameController)
protected func OnClose() {
    if IsDefined(this.m_shards) {
        this.m_shards.Stop();
    }
    wrappedMethod();
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsSetup() {
    let bridge: ref<ShardsBridge> = ShardsBridge.Get(this.m_player.GetGame());
    if !IsDefined(bridge) {
        return;
    }
    let list: wref<inkWidget> = inkWidgetRef.Get(this.m_content);
    let icon: wref<inkWidget> = inkWidgetRef.Get(this.m_icon);
    let track: wref<inkWidget> = inkWidgetRef.Get(this.m_trackName);
    let area: wref<inkCompoundWidget> = ShardsUtil.CommonAncestor(list, icon);
    if !IsDefined(area) {
        area = this.GetRootCompoundWidget();
    }
    this.m_shardsArea = area;
    ArrayClear(this.m_shardsHidden);
    let parts: array<wref<inkWidget>>;
    ArrayPush(parts, icon);
    ArrayPush(parts, track);
    ArrayPush(parts, list);
    ArrayPush(parts, inkWidgetRef.Get(this.m_radioVolumeSettings));
    ArrayPush(parts, inkWidgetRef.Get(this.m_scrollControllerWidget));
    ArrayPush(parts, inkWidgetRef.Get(this.m_scrollArea));
    for p in parts {
        let branch: wref<inkWidget> = ShardsUtil.Branch(area, p);
        if IsDefined(branch) && !ArrayContains(this.m_shardsHidden, branch) {
            ArrayPush(this.m_shardsHidden, branch);
        }
    }

    this.m_shardsHeader = ShardsUtil.FindHeader(this.GetRootCompoundWidget(), list, track, 0);
    if IsDefined(this.m_shardsHeader) {
        let s: String = this.m_shardsHeader.GetText();
        let loc: String = GetLocalizedText(s);
        this.m_shardsHeaderText = StrLen(loc) > 0 ? loc : s;
    }

    let fontSize: Int32 = 38;
    let trackText: wref<inkText> = track as inkText;
    if IsDefined(trackText) && trackText.GetFontSize() > 10 {
        fontSize = trackText.GetFontSize();
    }
    this.m_shards = ShardsPanel.Create(this, fontSize);
    this.m_shards.Attach(bridge);
    let index: Int32 = -1;
    for h in this.m_shardsHidden {
        let i: Int32 = ShardsUtil.ChildIndex(area, h);
        if i >= 0 && (index < 0 || i < index) {
            index = i;
        }
    }
    if index >= 0 {
        this.m_shards.Reparent(area, index);
    } else {
        this.m_shards.Reparent(area);
    }
    this.m_shards.GetRootWidget().SetVisible(false);

    // Fallback tab hint when no window title was found.
    if !IsDefined(this.m_shardsHeader) {
        let tag: ref<inkText> = ShardsUtil.Text(this.GetRootCompoundWidget(), 34, n"MainColors.Blue", 0.9);
        tag.SetMargin(inkMargin(60.0, 60.0, 0.0, 0.0));
        this.m_shardsTag = tag;
    }
    this.ShardsUpdateHeader();

    // Left it on SHARDS last time: open straight on SHARDS (no Radioport flash).
    if bridge.lastTab == 1 {
        if bridge.areaW >= 200.0 && bridge.areaH >= 200.0 {
            this.ShardsSwitchEx(true, false);
        } else {
            // first time this session: size unknown until the popup is laid out, so just keep Radioport invisible
            for hw in this.m_shardsHidden {
                hw.SetOpacity(0.0);
            }
        }
    }
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsReveal() {
    for hw in this.m_shardsHidden {
        hw.SetOpacity(1.0);
    }
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsMeasure() -> Vector3 {
    let area: wref<inkCompoundWidget> = this.m_shardsArea;
    let w: Float = 0.0;
    let h: Float = 0.0;
    let top: Float = 0.0;
    let isCanvas: Bool = IsDefined(area as inkCanvas);
    let isRow: Bool = IsDefined(area as inkHorizontalPanel);
    if isCanvas {
        w = ShardsUtil.Width(area);
        h = ShardsUtil.Height(area);
        top = h;
        for hw in this.m_shardsHidden {
            let m: inkMargin = hw.GetMargin();
            top = MinF(top, m.top);
        }
        if top >= h * 0.6 {
            top = 0.0;
        }
        h -= top;
    } else {
        for hw in this.m_shardsHidden {
            if isRow {
                w += ShardsUtil.Width(hw);
                h = MaxF(h, ShardsUtil.Height(hw));
            } else {
                w = MaxF(w, ShardsUtil.Width(hw));
                h += ShardsUtil.Height(hw);
            }
        }
    }
    let bridge: ref<ShardsBridge> = ShardsBridge.Get(this.m_player.GetGame());
    if w >= 200.0 && h >= 200.0 {
        if IsDefined(bridge) {
            bridge.areaW = w;
            bridge.areaH = h;
            bridge.areaTop = top;
        }
    } else {
        if IsDefined(bridge) && bridge.areaW >= 200.0 {
            w = bridge.areaW;
            h = bridge.areaH;
            top = bridge.areaTop;
        }
    }
    return Vector3(w, h, top);
}

// Size the screen to exactly the space of what it replaces.
@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsFit() {
    let m: Vector3 = this.ShardsMeasure();
    this.m_shards.GetRootWidget().SetMargin(inkMargin(0.0, m.Z, 0.0, 0.0));
    this.m_shards.Build(m.X, m.Y);
    this.m_shards.Shown();
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsUpdateHeader() {
    // Remember the game's own title (it may be filled in after setup), unless it's already our text.
    if IsDefined(this.m_shardsHeader) {
        let cur: String = this.m_shardsHeader.GetText();
        let loc: String = GetLocalizedText(cur);
        let plain: String = StrLen(loc) > 0 ? loc : cur;
        if StrLen(plain) > 0 && !StrContains(plain, "Shards") {
            this.m_shardsHeaderText = plain;
        }
    }
    let radio: String = StrLen(this.m_shardsHeaderText) > 0 ? this.m_shardsHeaderText : "Radio";
    let text: String = this.m_shardsOn ? "Shards     [1] " + radio : radio + "     [3] Shards";
    if IsDefined(this.m_shardsHeader) {
        this.m_shardsHeader.SetText(text);
    }
    if IsDefined(this.m_shardsTag) {
        this.m_shardsTag.SetText(text);
    }
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsSwitch(on: Bool) {
    this.ShardsSwitchEx(on, true);
}

@if(ModuleExists("Codeware.UI"))
@addMethod(VehicleRadioPopupGameController)
private func ShardsSwitchEx(on: Bool, sound: Bool) {
    if !IsDefined(this.m_shards) || Equals(on, this.m_shardsOn) {
        return;
    }
    if on {
        let m: Vector3 = this.ShardsMeasure();
        this.m_shards.GetRootWidget().SetMargin(inkMargin(0.0, m.Z, 0.0, 0.0));
        this.m_shards.Build(m.X, m.Y);
    }
    this.m_shardsOn = on;
    for hw in this.m_shardsHidden {
        hw.SetVisible(!on);
        hw.SetOpacity(1.0);
    }
    this.m_shards.GetRootWidget().SetVisible(on);
    let bridge: ref<ShardsBridge> = ShardsBridge.Get(this.m_player.GetGame());
    if IsDefined(bridge) {
        bridge.lastTab = on ? 1 : 0;
    }
    if on {
        this.m_shards.Shown();
    } else {
        this.m_shards.StopTyping();
    }
    this.ShardsUpdateHeader();
    if sound {
        this.PlaySound(n"Holocall", n"Navigation");
    }
}

// ------------------------------------------------------------------------------------------------
// While typing a SHARDS search, letters must not open the map (M), journal (J), inventory (I)...
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
@wrapMethod(gameuiInGameMenuGameController)
protected cb func OnAction(action: ListenerAction, consumer: ListenerActionConsumer) -> Bool {
    let player: ref<GameObject> = this.GetPlayerControlledObject();
    if IsDefined(player) {
        let bridge: ref<ShardsBridge> = ShardsBridge.Get(player.GetGame());
        if IsDefined(bridge) && bridge.HotkeysBlocked() {
            let name: CName = ListenerAction.GetName(action);
            if Equals(name, n"OpenMapMenu") || Equals(name, n"OpenJournalMenu") || Equals(name, n"OpenPerksMenu")
                || Equals(name, n"OpenInventoryMenu") || Equals(name, n"OpenCraftingMenu") || Equals(name, n"OpenHubMenu")
                || Equals(name, n"OpenPauseMenu") || Equals(name, n"QuickSave") || Equals(name, n"QuickLoad") {
                ListenerActionConsumer.Consume(consumer);
                return false;
            }
        }
    }
    return wrappedMethod(action, consumer);
}

// ------------------------------------------------------------------------------------------------
// Hold the radio key anywhere: in missions, scenes and cars where the game has the radio switched
// off, holding the key still opens SHARDS. If the game opens the radio by itself, nothing changes.
// A tap (under 0.2 s) stays the game's own on/off toggle.
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
public class ShardsRadioKey extends IScriptable {
    public let popups: wref<PopupsManager>;
    public let game: GameInstance;
    public let down: Bool;
    public let pressId: Int32;
    public let downAt: Float;

    protected cb func OnAction(action: ListenerAction, consumer: ListenerActionConsumer) -> Bool {
        let name: CName = ListenerAction.GetName(action);
        if !Equals(name, n"PocketRadio") && !Equals(name, n"VehicleInsideWheel") {
            return false;
        }
        if ListenerAction.IsButtonJustPressed(action) {
            this.down = true;
            this.downAt = EngineTime.ToFloat(GameInstance.GetEngineTime(this.game));
            this.pressId += 1;
            let check: ref<ShardsRadioHoldCheck> = new ShardsRadioHoldCheck();
            check.key = this;
            check.id = this.pressId;
            GameInstance.GetDelaySystem(this.game).DelayCallback(check, 0.45, true);
        } else {
            if ListenerAction.IsButtonJustReleased(action) {
                this.down = false;
                let held: Float = EngineTime.ToFloat(GameInstance.GetEngineTime(this.game)) - this.downAt;
                let bridge: ref<ShardsBridge> = ShardsBridge.Get(this.game);
                if held <= 0.25 && IsDefined(bridge) && ShardsBridge.Unlocked(this.game) {
                    bridge.Send("radiotap", "", 0);
                }
            }
        }
        return false;
    }

    public func Check(id: Int32) {
        if !ShardsBridge.Unlocked(this.game) {
            return;
        }
        if this.down && id == this.pressId && IsDefined(this.popups) {
            this.popups.ShardsOpenRadio();
        }
    }
}

@if(ModuleExists("Codeware.UI"))
public class ShardsRadioHoldCheck extends DelayCallback {
    public let key: wref<ShardsRadioKey>;
    public let id: Int32;

    public func Call() {
        if IsDefined(this.key) {
            this.key.Check(this.id);
        }
    }
}

@if(ModuleExists("Codeware.UI"))
@addField(PopupsManager)
let shardsKey: ref<ShardsRadioKey>;

@if(ModuleExists("Codeware.UI"))
@addMethod(PopupsManager)
public func ShardsOpenRadio() -> Bool {
    if this.m_blackboard.GetBool(GetAllBlackboardDefs().UIGameData.Popup_Radio_IsShown) {
        return false;
    }
    if !this.CanShowExclusivePopUp() {
        return false;
    }
    this.SpawnVehicleRadioPopup();
    return true;
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(PopupsManager)
protected cb func OnPlayerAttach(playerPuppet: ref<GameObject>) -> Bool {
    let r: Bool = wrappedMethod(playerPuppet);
    this.shardsKey = new ShardsRadioKey();
    this.shardsKey.popups = this;
    this.shardsKey.game = playerPuppet.GetGame();
    playerPuppet.RegisterInputListener(this.shardsKey, n"PocketRadio");
    playerPuppet.RegisterInputListener(this.shardsKey, n"VehicleInsideWheel");
    let bridge: ref<ShardsBridge> = ShardsBridge.Get(playerPuppet.GetGame());
    if IsDefined(bridge) {
        bridge.popups = this;
    }
    return r;
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(PopupsManager)
protected cb func OnPlayerDetach(playerPuppet: ref<GameObject>) -> Bool {
    if IsDefined(this.shardsKey) {
        playerPuppet.UnregisterInputListener(this.shardsKey);
        this.shardsKey = null;
    }
    return wrappedMethod(playerPuppet);
}

// ------------------------------------------------------------------------------------------------
// Radio works everywhere: the game's own Radioport and car radio stop being locked by missions,
// scenes and rides (the red Z). Turn off in Settings > Mods > SHARDS to get the vanilla locks back.
// ------------------------------------------------------------------------------------------------
@if(ModuleExists("Codeware.UI"))
@wrapMethod(PocketRadio)
public final func IsRestricted() -> Bool {
    if IsDefined(this.m_player) && ShardsBridge.Unlocked(this.m_player.GetGame()) {
        return false;
    }
    return wrappedMethod();
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(HotkeyConsumableWidgetController)
private final func IsRadioEnabled() -> Bool {
    if wrappedMethod() {
        return true;
    }
    let player: ref<GameObject> = this.GetPlayerControlledObject();
    return IsDefined(player) && ShardsBridge.Unlocked(player.GetGame()) && !this.m_IsPoliceVehicle;
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(QuickSlotsDisabledDecisions)
public final const func ToPocketRadioWheel(const stateContext: ref<StateContext>, const scriptInterface: ref<StateGameScriptInterface>) -> Bool {
    if wrappedMethod(stateContext, scriptInterface) {
        return true;
    }
    return scriptInterface.IsActionJustHeld(n"PocketRadio") && ShardsBridge.Unlocked(scriptInterface.executionOwner.GetGame());
}

@if(ModuleExists("Codeware.UI"))
@wrapMethod(PopupsManager)
private final func TrySpawnVehicleRadioPopup() -> Void {
    let player: ref<GameObject> = this.GetPlayerControlledObject();
    if IsDefined(player) && ShardsBridge.Unlocked(player.GetGame()) && !this.m_blackboard.GetBool(GetAllBlackboardDefs().UIGameData.Popup_Radio_IsShown) {
        this.SpawnVehicleRadioPopup();
        return;
    }
    wrappedMethod();
}
