import UIKit
import WebKit
import Network
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
import SafariServices
import QuickLook

/// Full-screen WKWebView shell around https://muse.ai
/// Persistent cookie store -> you log in once, session survives relaunch.
final class RootViewController: UIViewController {

    private static let homeURL = URL(string: "https://muse.ai/")!

    fileprivate static func isMuseHost(_ host: String) -> Bool {
        host == "muse.ai" || host.hasSuffix(".muse.ai")
    }
    private static let safariUA = "Version/17.0 Mobile/15E148 Safari/604.1"

    private var webView: WKWebView!
    private var popupController: UIViewController?
    private let progressBar = UIProgressView(progressViewStyle: .bar)
    private let refreshControl = UIRefreshControl()
    private var progressObservation: NSKeyValueObservation?
    private var errorView: UIView?
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    private var downloadObservations: [ObjectIdentifier: NSKeyValueObservation] = [:]
    // Connection recovery state. All event-driven (foreground return,
    // network path change, stuck-send marker): no timers polling the
    // page, per the v1.1.0 heat fix.
    private let pathMonitor = NWPathMonitor()
    private var lastPathSignature: String?
    private var backgroundedAt: Date?
    private var lastKickAt = Date.distantPast
    private var lastStuckReloadAt = Date.distantPast
    private var probeGeneration = 0
    private var pendingDraft: String?
    // Native cover overlay: muse.ai takes ~2s to first paint on
    // cold start, and a long background stay can get the web
    // content process jetsammed, so returning used to show a
    // blank white page (plus the progress bar) while it reloads.
    // The cover hides both, in one plain style everywhere
    // (cold start, foreground recovery, shell-initiated
    // reloads): white background, centered spinner, "Muse"
    // below it. Removed on first paint / didFinish, or when
    // the foreground probe confirms the page is alive.
    // One-shot failsafe only -- no polling, per the v1.1.0
    // heat fix. No snapshot is held across the background
    // stay (a full-screen bitmap would raise jetsam risk,
    // the opposite of keep-alive; WKWebView has no supported
    // background keep-alive anyway).
    private var coverOverlay: UIView?
    private var coverFailsafe: DispatchWorkItem?
    private var coverFailsafeRearms = 0
    private var lastBlankReloadAt = Date.distantPast
    // System image preview (QLPreviewController): file handed to
    // QuickLook, deleted when the preview is dismissed.
    private var previewItemURL: URL?
    private var previewFetchInFlight = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        configureWebView()
        // Start the load before any chrome/recovery setup so the
        // network round trip overlaps it instead of waiting on it.
        loadHome()
        configureChrome()
        configureRecovery()
        showCoverOverlay(failsafeAfter: 8)
        Self.cleanStaleTempDirs()
    }

    /// Downloads, previews and upload copies live in tmp and
    /// are useless after the session that made them, but tmp
    /// survives overwrite installs and iOS only purges it under
    /// storage pressure -- large attachments would pile up.
    /// Clear our own temp dirs once at launch (nothing in them
    /// can be in use yet), off the main thread. Website data
    /// (login/cache) and UserDefaults are deliberately kept.
    private static func cleanStaleTempDirs() {
        DispatchQueue.global(qos: .utility).async {
            clearAllTempContents()
        }
    }

    /// Everything in tmp is disposable: our download /
    /// preview / upload copies plus WebKit's own temp
    /// files. Clearing only our three named dirs left
    /// 1.28 GB behind (device storage breakdown
    /// 2026-12-21). Called at launch (nothing in use yet)
    /// and from the settings clear-cache action.
    static func clearAllTempContents() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        let items = (try? fm.contentsOfDirectory(
            at: tmp, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            try? fm.removeItem(at: item)
        }
    }

    private func showCoverOverlay(failsafeAfter: TimeInterval = 15) {
        guard coverOverlay == nil else { return }
        let overlay = UIView()
        overlay.translatesAutoresizingMaskIntoConstraints = false
        // Always the plain white style, even in dark mode:
        // white background, gray spinner, "Muse" below it.
        overlay.backgroundColor = .white
        overlay.overrideUserInterfaceStyle = .light
        view.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.color = UIColor(white: 0.55, alpha: 1)
        spinner.startAnimating()
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.text = "Muse"
        label.font = .systemFont(ofSize: 17, weight: .medium)
        label.textColor = UIColor(white: 0.55, alpha: 1)
        overlay.addSubview(spinner)
        overlay.addSubview(label)
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            spinner.centerYAnchor.constraint(
                equalTo: overlay.centerYAnchor, constant: -18),
            label.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            label.topAnchor.constraint(
                equalTo: spinner.bottomAnchor, constant: 12)
        ])
        coverOverlay = overlay
        coverFailsafeRearms = 0
        armCoverFailsafe(after: failsafeAfter)
    }

    // One-shot failsafe: never trap the user behind the cover if
    // navigation events never arrive (offline, hung load -- the
    // native error view / page error screen takes over). While a
    // load is genuinely still running it re-arms a bounded number
    // of times instead of revealing the white page mid-reload;
    // a timer that came due while suspended must not strip the
    // cover the moment the user returns.
    private func armCoverFailsafe(after delay: TimeInterval) {
        coverFailsafe?.cancel()
        let failsafe = DispatchWorkItem { [weak self] in
            guard let self, self.coverOverlay != nil else { return }
            if self.webView.isLoading, self.coverFailsafeRearms < 3 {
                self.coverFailsafeRearms += 1
                self.armCoverFailsafe(after: 10)
                return
            }
            self.hideCoverOverlay()
        }
        coverFailsafe = failsafe
        DispatchQueue.main.asyncAfter(deadline: .now() + delay,
                                      execute: failsafe)
    }

    private func hideCoverOverlay() {
        coverFailsafe?.cancel()
        coverFailsafe = nil
        guard let overlay = coverOverlay else { return }
        coverOverlay = nil
        UIView.animate(withDuration: 0.2, animations: {
            overlay.alpha = 0
        }, completion: { _ in
            overlay.removeFromSuperview()
        })
    }

    // MARK: - Setup

    private func configureWebView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()            // persist login
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let controller = WKUserContentController()
        // Viewport zoom stays locked (maximum-scale=1): with 5 the
        // whole chat page pinch-zoomed, not just image previews
        // (v1.1.2 regression). Image taps open the system preview
        // (QLPreviewController) instead of the page viewer, whose
        // zoom refreshed/re-rendered mid-gesture.
        let meta = "var m=document.querySelector('meta[name=viewport]');"
            + "if(m){m.setAttribute('content','width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover');}"
        controller.addUserScript(WKUserScript(source: meta,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Keyboard return key shows "发送" (send) instead of "换行" (newline).
        // Label only: enterkeyhint attribute, no key handling changes.
        let enterKey = """
        (function(){
          var sel='textarea,[contenteditable="true"],[contenteditable=""],input[type="text"],input[type="search"]';
          function apply(root){
            if(root.querySelectorAll){root.querySelectorAll(sel).forEach(function(el){
              if(el.getAttribute('enterkeyhint')!=='send'){el.setAttribute('enterkeyhint','send');}
            });}
          }
          apply(document);
          // Only re-scan when a mutation actually added an editable
          // element. Streaming replies mutate the DOM constantly;
          // re-running querySelectorAll over the whole document on
          // every burst was a steady CPU/heat source for nothing.
          var pending=false;
          var obs=new MutationObserver(function(muts){
            // Background: skip entirely (focusin re-applies the
            // hint when the user returns and taps the composer).
            if(document.hidden){return;}
            if(pending){return;}
            var relevant=false;
            // Whole-batch budget: a streaming burst cannot make
            // this walk unbounded addedNodes. An editable added
            // past the budget still gets the hint via focusin.
            var budget=200;
            for(var i=0;i<muts.length&&!relevant;i++){
              // Typing mutates inside the composer on every
              // keystroke; a new editable never appears inside
              // another editable, and focusin still applies the
              // hint on tap. One inherited-property read skips
              // the whole addedNodes walk for typing batches.
              if(muts[i].target.isContentEditable){continue;}
              var added=muts[i].addedNodes;
              for(var j=0;j<added.length;j++){
                if(--budget<0){return;}
                var n=added[j];
                if(n.nodeType!==1){continue;}
                if(n.matches&&n.matches(sel)){relevant=true;break;}
                // Leaf / code nodes cannot contain an editable
                // descendant; skip the subtree selector scan that
                // streaming markdown otherwise triggers constantly.
                if(n.childElementCount===0){continue;}
                if(n.tagName==='PRE'||n.tagName==='CODE'){continue;}
                if(n.querySelector&&n.querySelector(sel)){
                  relevant=true; break;
                }
              }
            }
            if(!relevant){return;}
            pending=true;
            setTimeout(function(){pending=false;apply(document);},300);
          });
          obs.observe(document.documentElement,{childList:true,subtree:true});
          document.addEventListener('focusin',function(e){
            var t=e.target;
            if(t&&t.matches&&t.matches(sel)){t.setAttribute('enterkeyhint','send');}
          },true);
        })();
        """
        controller.addUserScript(WKUserScript(source: enterKey,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Partial text selection + no double long-press menu.
        // muse.ai disables user-select, so long-press only offers
        // whole-message copy; and its own long-press menu (reactions /
        // 回复 / 复制 / 共享页面) pops up over the native selection
        // handles, covering the system copy menu.
        // Fix, scoped strictly to message bubbles:
        //  1. CSS re-enables selection on text elements only.
        //  2. Capture-phase pointerdown/touchstart inside a bubble
        //     stopPropagation (never preventDefault), so the page's
        //     long-press timer never starts, while native selection
        //     and scrolling still work. Click is a separate event and
        //     is untouched, so taps inside bubbles keep working.
        //  3. Fallback: if the page menu still appears, hide it --
        //     matched as a fixed/absolute overlay containing the
        //     exact 回复/复制/共享页面 rows, never a static bubble.
        // Bubble detection is deliberately conservative and chrome
        // (bottom nav, sidebar drawer, header, composer, dialogs,
        // menus, buttons, links, inputs) is excluded first: an
        // earlier version stopped touch propagation for every plain
        // div/span and killed bottom-nav/sidebar taps, whose rows
        // are plain divs with page-level pointer handlers. Anything
        // not positively identified as a bubble is left alone.
        let selectable = """
        (function(){
          if(document.getElementById('muselite-selectable')){return;}
          var s=document.createElement('style');
          s.id='muselite-selectable';
          s.textContent=
            'p,span,li,code,pre,blockquote,td,th,h1,h2,h3,h4,h5,h6{'
            +'-webkit-user-select:text !important;user-select:text !important;'
            +'-webkit-touch-callout:default !important;}'
            +'button,input,textarea,select,a,[role="button"],[role="link"],'
            +'[role="menu"],[role="menuitem"],[role="dialog"],[role="tab"],'
            +'[role="listbox"],[role="option"],[tabindex],nav,header,footer,aside{'
            +'-webkit-user-select:none !important;user-select:none !important;'
            +'-webkit-touch-callout:none !important;}';
          (document.head||document.documentElement).appendChild(s);
          var interactive='a,button,input,textarea,select,label,img,video,svg,'
            +'[role="button"],[role="link"],[role="menu"],[role="menuitem"],'
            +'[role="dialog"],[role="tab"],[role="listbox"],[role="option"],'
            +'[contenteditable="true"],[contenteditable=""]';
          var chromeSel='nav,header,footer,aside,[role="navigation"],'
            +'[role="banner"],[role="contentinfo"],[role="complementary"],'
            +'[role="dialog"],[role="menu"],[role="tablist"]';
          // App chrome by structure, whatever the markup: bottom tab
          // bar / composer (short, full-width, flush with viewport
          // bottom), top bar, sidebar drawer (tall, partial-width,
          // flush left), and any fixed/sticky overlay that is not a
          // full-screen app root.
          function inChrome(el){
            if(el.closest&&el.closest(chromeSel)){return true;}
            var vw=window.innerWidth, vh=window.innerHeight;
            var n=el, depth=0;
            while(n&&n!==document.body&&n!==document.documentElement&&depth<14){
              var cs=getComputedStyle(n), r=n.getBoundingClientRect();
              if(r.width>=vw*0.9&&r.height>=28&&r.height<=120
                 &&Math.abs(r.bottom-vh)<=6){return true;}
              if(r.width>=vw*0.9&&r.height>=28&&r.height<=120
                 &&r.top<=6){return true;}
              if(r.left<=6&&r.width>=vw*0.55&&r.width<=vw*0.93
                 &&r.height>=vh*0.85){return true;}
              if(cs.position==='fixed'
                 &&!(r.width>=vw*0.98&&r.height>=vh*0.98)){return true;}
              if(cs.position==='sticky'&&r.height<=160){return true;}
              if(r.height<=200&&r.width>=vw*0.8&&n!==el&&n.querySelector
                 &&n.querySelector('textarea,input,[contenteditable="true"]')
                 ){return true;}
              n=n.parentElement; depth++;
            }
            return false;
          }
          // At least 2 non-space chars of text, without building the
          // element's whole textContent string (a long message made
          // every tap concatenate its full subtree, twice).
          function hasText(el){
            var walker=document.createTreeWalker(el,NodeFilter.SHOW_TEXT);
            var node, seen=0;
            while((node=walker.nextNode())){
              seen+=(node.nodeValue||'').trim().length;
              if(seen>=2){return true;}
            }
            return false;
          }
          // Positive bubble identification only: a class/id/testid
          // naming it a message, or a rounded, filled, static/
          // relative box of bubble proportions holding text.
          function bubbleOf(t){
            if(!t||!t.closest||t===document.body){return null;}
            if(t.closest(interactive)){return null;}
            if(inChrome(t)){return null;}
            var vw=window.innerWidth, vh=window.innerHeight;
            var el=t, depth=0;
            while(el&&el!==document.body&&depth<10){
              var cls='';
              if(el.className){
                cls=(typeof el.className==='string')?el.className
                  :(el.className.baseVal||'');
              }
              var name=cls+' '+(el.id||'')+' '
                +(el.getAttribute?(el.getAttribute('data-testid')||''):'')+' '
                +(el.getAttribute?(el.getAttribute('data-role')||''):'');
              if(/message|bubble|prose|markdown|chat[-_]?(item|turn|message)/i
                   .test(name)){return el;}
              var cs=getComputedStyle(el), r=el.getBoundingClientRect();
              var radius=parseFloat(cs.borderTopLeftRadius)||0;
              var bg=cs.backgroundColor;
              var hasBg=bg&&bg!=='transparent'&&bg!=='rgba(0, 0, 0, 0)';
              if(radius>=10&&hasBg&&hasText(el)
                 &&r.width>=vw*0.12&&r.width<=vw*0.97
                 &&r.height>=28&&r.height<=vh*0.75
                 &&(cs.position==='static'||cs.position==='relative')
                 &&el.querySelector('p,span,li,code,pre,blockquote,'
                   +'h1,h2,h3,h4,h5,h6,td,th')
                 &&!el.querySelector('textarea,input,[contenteditable="true"]')){
                return el;
              }
              el=el.parentElement; depth++;
            }
            return null;
          }
          // pointerdown and touchstart both fire for one tap, and
          // both must be stopped (the page may listen to either),
          // but bubbleOf() only needs to run once per tap.
          var lastPress={target:null,at:0,bubble:false};
          function onPress(e){
            var now=Date.now();
            if(lastPress.target!==e.target||now-lastPress.at>300){
              lastPress={target:e.target,at:now,
                bubble:!!bubbleOf(e.target)};
            }
            if(lastPress.bubble){
              e.stopPropagation();
              e.stopImmediatePropagation();
            }
          }
          document.addEventListener('pointerdown',onPress,true);
          document.addEventListener('touchstart',onPress,
            {capture:true,passive:true});
          document.addEventListener('contextmenu',function(e){
            var t=e.target;
            if(t&&t.closest&&t.closest(interactive)){return;}
            if(inChrome(t)){return;}
            e.preventDefault();
            e.stopPropagation();
            e.stopImmediatePropagation();
          },true);
          // Fallback menu hider. The page menu is an overlay card
          // with exact-label rows; a message merely discussing
          // 回复/复制/共享页面 is static and never matches.
          var labelSets=[['回复','复制','共享页面'],
                         ['Reply','Copy','Share page']];
          function hasExactLabels(el,set){
            var leaves=el.querySelectorAll('*'), found={};
            for(var i=0;i<leaves.length;i++){
              if(leaves[i].childElementCount>0){continue;}
              var txt=(leaves[i].textContent||'').trim();
              if(set.indexOf(txt)>=0){found[txt]=true;}
            }
            return set.every(function(x){return found[x];});
          }
          function hidePageMenu(){
            if(!document.body){return;}
            var walker=document.createTreeWalker(
              document.body,NodeFilter.SHOW_TEXT);
            var node;
            while((node=walker.nextNode())){
              var txt=node.nodeValue||'';
              if(txt.indexOf('共享页面')<0
                 &&txt.indexOf('Share page')<0){continue;}
              var el=node.parentElement, depth=0;
              while(el&&el!==document.body&&depth<8){
                var cs=getComputedStyle(el);
                var r=el.getBoundingClientRect();
                var overlay=cs.position==='fixed'
                  ||cs.position==='absolute';
                if(overlay&&r.width>0&&r.width<=window.innerWidth*0.95
                   &&r.height>0&&r.height<=window.innerHeight*0.7
                   &&labelSets.some(function(set){
                       return hasExactLabels(el,set);})){
                  el.style.setProperty('display','none','important');
                  return;
                }
                el=el.parentElement; depth++;
              }
            }
          }
          // Event-driven, NOT a 400ms interval: hidePageMenu walks
          // every text node in the document, so polling it 2.5x/sec
          // over a long chat was the shell's biggest heat source.
          // The page menu only appears after a long press, so a
          // plain tap / scroll schedules nothing at all, and a held
          // press gets exactly one walk (was three per tap).
          var menuTimer=null, pressAt=0, pressX=0, pressY=0;
          function armMenuCheck(delay){
            if(menuTimer){clearTimeout(menuTimer);}
            menuTimer=setTimeout(function(){
              menuTimer=null; hidePageMenu();
            },delay);
          }
          function pressStart(e){
            var t=e.touches?e.touches[0]:e;
            if(!t){return;}
            var now=Date.now();
            if(now-pressAt<300){return;}  // pointer+touch duplicate
            pressAt=now; pressX=t.clientX; pressY=t.clientY;
            armMenuCheck(750);
          }
          function pressEnd(){
            // Released quickly: a tap, no menu is coming.
            if(menuTimer&&Date.now()-pressAt<400){
              clearTimeout(menuTimer); menuTimer=null;
            }
          }
          function pressMove(e){
            var t=e.touches?e.touches[0]:e;
            if(!t||!menuTimer){return;}
            if(Math.abs(t.clientX-pressX)+Math.abs(t.clientY-pressY)>12){
              clearTimeout(menuTimer); menuTimer=null;  // scrolling
            }
          }
          document.addEventListener('pointerdown',pressStart,true);
          document.addEventListener('touchstart',pressStart,
            {capture:true,passive:true});
          document.addEventListener('pointerup',pressEnd,true);
          document.addEventListener('pointercancel',pressEnd,true);
          document.addEventListener('touchend',pressEnd,
            {capture:true,passive:true});
          document.addEventListener('touchcancel',pressEnd,
            {capture:true,passive:true});
          document.addEventListener('pointermove',pressMove,
            {capture:true,passive:true});
          document.addEventListener('touchmove',pressMove,
            {capture:true,passive:true});
          document.addEventListener('contextmenu',function(){
            armMenuCheck(300);
          },true);
        })();
        """
        controller.addUserScript(WKUserScript(source: selectable,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Hide the bottom tab bar while the keyboard is up or a space
        // (web artifact) is open. With the keyboard it otherwise sits
        // between the composer and the keyboard wasting space; with a
        // space open it overlays the space's own bottom action bar
        // (every space, not just ones patched individually), because
        // the space frame extends behind the tab bar. The space has
        // its own header close button, so the tab bar is redundant
        // while it is open and comes back when it closes.
        // No stable selector is known, so candidates are matched by
        // structure: fixed/absolute, full-width, short, flush with the
        // bottom of the viewport, several tappable children, and no
        // text input inside (that would be the composer itself).
        // Hiding the bar alone left a blank strip: its outer wrapper
        // still occupied height, the page kept bottom padding reserved
        // for the bar, and the composer stayed parked above the gap.
        // So also collapse the wrapper chain, trim that bottom
        // padding/margin, and shift the composer down into the freed
        // space; everything is recorded and restored when the
        // keyboard goes away.
        let hideNav = """
        (function(){
          var records=[];   // {el, prop, value, priority}
          var applied=false;
          var appliedVvH=0; // visualViewport height when collapse() ran
          var redoTimer=null; // trailing geometry redo (see setHidden)
          var attemptedAt=0; // last collapse() attempt (throttles full-DOM scan)
          function isEditable(el){
            return el&&(el.tagName==='TEXTAREA'||el.tagName==='INPUT'
              ||el.isContentEditable);
          }
          function setStyle(el,prop,value){
            for(var i=0;i<records.length;i++){
              if(records[i].el===el&&records[i].prop===prop){return;}
            }
            records.push({el:el,prop:prop,
              value:el.style.getPropertyValue(prop),
              priority:el.style.getPropertyPriority(prop)});
            el.style.setProperty(prop,value,'important');
          }
          function restoreAll(){
            records.forEach(function(r){
              if(r.value){r.el.style.setProperty(r.prop,r.value,r.priority);}
              else{r.el.style.removeProperty(r.prop);}
            });
            records=[]; applied=false; appliedVvH=0; attemptedAt=0;
            if(redoTimer){clearTimeout(redoTimer); redoTimer=null;}
          }
          function candidates(){
            var out=[], vh=window.innerHeight, vw=window.innerWidth;
            var all=document.body?document.body.querySelectorAll('*'):[];
            for(var i=0;i<all.length;i++){
              var el=all[i], cs=getComputedStyle(el);
              if(cs.position!=='fixed'&&cs.position!=='absolute'){continue;}
              if(cs.display==='none'||cs.visibility==='hidden'){continue;}
              var r=el.getBoundingClientRect();
              if(r.height<36||r.height>96){continue;}
              if(r.width<vw*0.8){continue;}
              if(Math.abs(r.bottom-vh)>4){continue;}
              if(el.querySelector('textarea,input,[contenteditable]')){continue;}
              var taps=el.querySelectorAll('a,button,[role="button"],svg');
              if(taps.length<3){continue;}
              out.push(el);
            }
            return out;
          }
          // Highest ancestor that is still just the tab-bar wrapper:
          // flush with the viewport bottom, short, and containing no
          // text input (so never the composer or the page itself).
          function wrapperOf(el){
            var vh=window.innerHeight, top=el;
            var p=el.parentElement;
            while(p&&p!==document.body&&p!==document.documentElement){
              var r=p.getBoundingClientRect();
              if(Math.abs(r.bottom-vh)>4||r.height>180){break;}
              if(p.querySelector('textarea,input,[contenteditable]')){break;}
              top=p; p=p.parentElement;
            }
            return top;
          }
          function collapse(){
            var vh=window.innerHeight, vw=window.innerWidth, freed=0;
            candidates().forEach(function(el){
              var w=wrapperOf(el);
              freed=Math.max(freed,w.getBoundingClientRect().height);
              setStyle(w,'display','none');
            });
            if(!freed){return;}
            applied=true;
            appliedVvH=window.visualViewport
              ?window.visualViewport.height:vh;
            // Trim bottom padding/margin the page reserved for the
            // bar: ancestors of the focused input, plus body/main.
            var trim=[];
            var ae=document.activeElement;
            if(isEditable(ae)){
              var n=ae;
              while(n&&n!==document.documentElement){trim.push(n);n=n.parentElement;}
            }
            [document.body,document.querySelector('main')].forEach(function(el){
              if(el&&trim.indexOf(el)<0){trim.push(el);}
            });
            trim.forEach(function(el){
              var cs=getComputedStyle(el);
              ['padding-bottom','margin-bottom'].forEach(function(prop){
                var v=parseFloat(cs.getPropertyValue(prop))||0;
                if(v>=freed*0.8){
                  setStyle(el,prop,Math.max(0,v-freed)+'px');
                }
              });
            });
            // Shift the composer down into the freed space if it is
            // parked exactly one bar-height above the viewport bottom.
            if(isEditable(ae)){
              var box=null, n2=ae;
              while(n2&&n2!==document.body){
                var r=n2.getBoundingClientRect();
                var cs2=getComputedStyle(n2);
                if(r.width>=vw*0.8&&r.height<=160
                   &&Math.abs(r.bottom-(vh-freed))<=12
                   &&(cs2.position==='fixed'||cs2.position==='absolute'
                      ||cs2.position==='sticky')){
                  box=n2; break;
                }
                n2=n2.parentElement;
              }
              if(box){
                var csb=getComputedStyle(box);
                var bottom=parseFloat(csb.bottom);
                if(!isNaN(bottom)&&bottom>0){
                  setStyle(box,'bottom',Math.max(0,bottom-freed)+'px');
                }else{
                  var t=csb.transform;
                  setStyle(box,'transform',
                    (t&&t!=='none'?t+' ':'')+'translateY('+freed+'px)');
                }
              }
            }
          }
          function setHidden(on){
            // collapse() scans every element with getComputedStyle;
            // run it once per on-state, never on every update tick.
            // (If no candidate was found, applied stays false and
            // the old code rescanned the whole DOM every second.)
            if(on){
              // Collapse computed against a different viewport
              // height (keyboard still animating, or a space was
              // covering the chat) trims/shifts for the wrong
              // geometry and leaves the composer parked above a
              // blank strip; applied=true then blocks any fresh
              // collapse until focus cycles. Redo it once the
              // height settles somewhere clearly different.
              var vvH=window.visualViewport
                ?window.visualViewport.height:window.innerHeight;
              if(applied&&Math.abs(vvH-appliedVvH)>40&&!redoTimer){
                // Trailing redo only, once the height settles:
                // redoing on every animation tick would thrash
                // restore/collapse full-DOM scans (Gemini review).
                redoTimer=setTimeout(function(){
                  redoTimer=null;
                  if(applied){restoreAll(); setHidden(true);}
                },200);
              }
              if(!applied&&Date.now()-attemptedAt>3000){
                attemptedAt=Date.now(); collapse();
              }
            }
            else if(applied||records.length||attemptedAt){restoreAll();}
          }
          function keyboardUp(){
            if(isEditable(document.activeElement)){return true;}
            var vv=window.visualViewport;
            return !!(vv&&vv.height<window.innerHeight*0.75);
          }
          // A space open in the shell: a near-full-width frame (the
          // artifact iframe) covering most of the viewport height
          // under the shell header, or a large modal/dialog overlay
          // holding one. Deliberately structural, like candidates():
          // chat embeds and inline previews are far shorter, the
          // sidebar drawer is partial-width, and dialogs that do
          // match (settings, image viewer) also want the tab bar
          // gone while they cover the screen. URL is only a bonus
          // signal, never required.
          function spaceOpen(){
            var path=location.pathname||'';
            if(/\\/(spaces?|artifacts?)(\\/|$)/i.test(path)){return true;}
            var vw=window.innerWidth, vh=window.innerHeight;
            function big(el){
              var cs=getComputedStyle(el);
              if(cs.display==='none'||cs.visibility==='hidden'){return false;}
              var r=el.getBoundingClientRect();
              return r.width>=vw*0.88&&r.height>=vh*0.45
                &&r.top<=vh*0.35&&r.bottom>=vh*0.72;
            }
            var frames=document.querySelectorAll('iframe');
            for(var i=0;i<frames.length;i++){
              if(big(frames[i])){return true;}
            }
            var overlays=document.querySelectorAll(
              '[role="dialog"],[aria-modal="true"],'
              +'[data-testid*="artifact" i],[data-testid*="space" i]');
            for(var j=0;j<overlays.length;j++){
              if(big(overlays[j])
                 &&overlays[j].querySelector('iframe')){return true;}
            }
            return false;
          }
          var wasSpace=false;
          function update(){
            var sp=spaceOpen();
            // Space just closed: the collapse state was computed
            // against the space layout (and possibly elements
            // React has since replaced). Restore everything and
            // let setHidden recollapse against the chat layout,
            // instead of leaving the composer floating above a
            // blank strip until a message is sent or the
            // keyboard is re-raised (device 2026-12-20).
            if(wasSpace&&!sp){restoreAll();}
            wasSpace=sp;
            setHidden(keyboardUp()||sp);
          }
          // Resize fires in bursts (keyboard animation); coalesce
          // to one trailing update instead of a DOM scan per tick.
          var updateTimer=null;
          function updateSoon(){
            if(updateTimer){return;}
            updateTimer=setTimeout(function(){
              updateTimer=null; update();
            },80);
          }
          document.addEventListener('focusin',function(){setTimeout(update,50);},true);
          document.addEventListener('focusout',function(){setTimeout(update,50);},true);
          if(window.visualViewport){
            window.visualViewport.addEventListener('resize',updateSoon);
          }
          window.addEventListener('resize',updateSoon);
          // Only react to mutations that can change spaceOpen():
          // an iframe/dialog appearing or disappearing. Streaming
          // text mutations (constant while a reply generates) used
          // to re-run update() every 300ms for nothing -- heat.
          var pending=false;
          // Cached so the scroll handler never queries the DOM:
          // refreshed only when an iframe/dialog actually changes.
          var hasIframe=!!document.querySelector('iframe');
          function spaceRelevant(node){
            if(!node||node.nodeType!==1){return false;}
            if(node.tagName==='IFRAME'){return true;}
            if(node.matches&&node.matches(
              '[role="dialog"],[aria-modal="true"]')){return true;}
            if(node.childElementCount===0){return false;}
            if(node.tagName==='PRE'||node.tagName==='CODE'){return false;}
            return !!(node.querySelector
              &&node.querySelector('iframe,[role="dialog"]'));
          }
          var obs=new MutationObserver(function(muts){
            // Background: skip (visibilitychange/pageshow below
            // re-check on return, so the nav is never left wrong).
            if(document.hidden){return;}
            if(pending){return;}
            var relevant=false;
            var budget=200;
            for(var i=0;i<muts.length&&!relevant;i++){
              // Typing batches land inside the composer; a space
              // iframe/dialog never appears inside an editable.
              // Skip before walking added/removed nodes and
              // running querySelector on each (per keystroke).
              if(muts[i].target.isContentEditable){continue;}
              var lists=[muts[i].addedNodes,muts[i].removedNodes];
              for(var k=0;k<2&&!relevant;k++){
                for(var j=0;j<lists[k].length;j++){
                  if(--budget<0){return;}
                  if(spaceRelevant(lists[k][j])){relevant=true;break;}
                }
              }
            }
            if(!relevant){return;}
            hasIframe=!!document.querySelector('iframe');
            pending=true;
            setTimeout(function(){pending=false;update();},300);
          });
          obs.observe(document.documentElement,{childList:true,subtree:true});
          // A large inline embed can scroll in/out of the spaceOpen
          // geometry without any DOM change; re-check on scroll,
          // but only when an iframe exists at all (cached flag --
          // querying per scroll tick taxed every chat scroll).
          var scrollPending=false;
          document.addEventListener('scroll',function(){
            if(scrollPending){return;}
            if(!applied&&!hasIframe){return;}
            scrollPending=true;
            setTimeout(function(){scrollPending=false;update();},300);
          },{capture:true,passive:true});
          // Safety net without polling: re-check when the page
          // becomes visible again, so the nav is never left hidden
          // after returning to the app. (Was setInterval 1000ms --
          // a permanent once-a-second wakeup plus DOM queries.)
          document.addEventListener('visibilitychange',function(){
            if(!document.hidden){update();}
          });
          window.addEventListener('pageshow',update);
        })();
        """
        controller.addUserScript(WKUserScript(source: hideNav,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Stuck-send recovery. When the chat socket dies half-open
        // (backgrounding, VPN node switch, Wi-Fi/5G handover) the page
        // shows 未确认送达 / 正在尝试发送 forever and nothing sends
        // until the app is killed and relaunched. Watch for that exact
        // status label: after 10s kick an 'online' event so the page
        // retries its socket; if the label is still there 25s later,
        // ask native to reload (draft preserved native-side).
        // Event-driven only -- a MutationObserver with a capped walk
        // (no layout reads unless a leaf's exact text matches) plus
        // one-shot timeouts while a marker is present. No interval,
        // no full-page scan; the v1.1.0 heat fix stays intact.
        let stuckSend = """
        (function(){
          if(window.__museliteStuckWatch){return;}
          window.__museliteStuckWatch=true;
          window.__museliteStuckOff=\(StuckRecovery.enabled ? "false" : "true");
          var markers={'未确认送达':1,'未送达':1,'正在尝试发送':1,
            '正在发送中':1,
            'Not delivered':1,'Trying to send':1,'Failed to send':1,
            'Sending':1};
          // 正在发送中 is also the normal label while a video
          // uploads, so it gets a long fuse: a 3.5MB clip stuck
          // on it forever (device 2026-12-21, had to kill the
          // app) is wedged, but a big upload needs its time.
          var slowMarkers={'正在发送中':1,'Sending':1};
          var redMarkers={'未确认送达':1,'未送达':1,
            'Not delivered':1,'Failed to send':1};
          var tracking=null, timers=[], reloadAsked=false;
          function candidate(el){
            if(!el||el.nodeType!==1||el.childElementCount>0){return false;}
            var text=(el.textContent||'').trim();
            if(!markers[text]){return false;}
            if(el.closest('p,pre,code,blockquote,textarea,input,'
              +'[contenteditable="true"],[contenteditable=""]')){return false;}
            var r=el.getBoundingClientRect();
            if(r.height<8||r.height>32||r.width<30||r.width>280){return false;}
            var cs=getComputedStyle(el);
            if(cs.display==='none'||cs.visibility==='hidden'){return false;}
            if(parseFloat(cs.fontSize)>16){return false;}
            if(redMarkers[text]){
              var m=/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)/.exec(cs.color||'');
              if(m){
                var R=+m[1],G=+m[2],B=+m[3];
                if(!(R>140&&R>G+40&&R>B+40)){return false;}
              }
            }
            return true;
          }
          function stillStuck(){
            return !!(tracking&&tracking.isConnected
              &&markers[(tracking.textContent||'').trim()]
              &&tracking.getBoundingClientRect().height>0);
          }
          // One-shot re-find if React replaced the label element.
          // Runs at most twice per stuck episode, never on a timer.
          function findMarker(){
            if(!document.body){return null;}
            var walker=document.createTreeWalker(
              document.body,NodeFilter.SHOW_TEXT);
            var node;
            while((node=walker.nextNode())){
              var v=node.nodeValue||'';
              if(v.length>24){continue;}
              if(markers[v.trim()]&&candidate(node.parentElement)){
                return node.parentElement;
              }
            }
            return null;
          }
          function check(stage){
            if(!stillStuck()){
              tracking=findMarker();
              if(!tracking){clearTimers();return;}
            }
            if(stage===0){
              try{window.dispatchEvent(new Event('online'));}catch(e){}
              // 正在发送中 total fuse ~30s (15+15): 100s was
              // worse than killing the app (user 2026-12-21).
              var slow=tracking
                &&slowMarkers[(tracking.textContent||'').trim()];
              timers.push(setTimeout(function(){check(1);},
                slow?15000:25000));
              return;
            }
            if(!navigator.onLine){
              window.addEventListener('online',function h(){
                window.removeEventListener('online',h);
                timers.push(setTimeout(function(){check(1);},15000));
              });
              return;
            }
            if(document.hidden){
              document.addEventListener('visibilitychange',function h(){
                if(document.hidden){return;}
                document.removeEventListener('visibilitychange',h);
                timers.push(setTimeout(function(){check(1);},10000));
              });
              return;
            }
            if(reloadAsked){return;}
            reloadAsked=true;
            try{
              window.webkit.messageHandlers.museliteRecovery
                .postMessage({action:'stuck-send'});
            }catch(e){}
          }
          function scan(node,budget){
            if(!node||budget.n<=0){return null;}
            budget.n--;
            if(node.nodeType===3){
              var v=node.nodeValue||'';
              if(v.length<=24&&markers[v.trim()]
                 &&candidate(node.parentElement)){
                return node.parentElement;
              }
              return null;
            }
            if(node.nodeType!==1){return null;}
            if(candidate(node)){return node;}
            var kids=node.childNodes;
            for(var i=0;i<kids.length;i++){
              var hit=scan(kids[i],budget);
              if(hit){return hit;}
              if(budget.n<=0){return null;}
            }
            return null;
          }
          function arm(el){
            if(window.__museliteStuckOff){return;}
            tracking=el;
            var slow=slowMarkers[(el.textContent||'').trim()];
            timers.push(setTimeout(function(){check(0);},
              slow?15000:10000));
          }
          var obs=new MutationObserver(function(muts){
            if(tracking){return;}
            // One budget for the whole batch (was 16 per added
            // node): a streaming burst cannot multiply the scan.
            var budget={n:96};
            for(var i=0;i<muts.length;i++){
              // Typing fires characterData/childList inside the
              // composer per keystroke; the stuck-send label
              // never lives inside an editable (candidate()
              // already excludes those). Skip before the scan.
              var tgt=muts[i].target;
              var tgtEl=tgt.nodeType===1?tgt:tgt.parentElement;
              if(tgtEl&&tgtEl.isContentEditable){continue;}
              // characterData counts against the same whole-batch
              // budget (was unbounded): streaming text mutations
              // are the biggest batches this observer sees. The
              // marker label re-appears in later batches if a
              // burst ever exhausts the budget first.
              if(muts[i].type==='characterData'){
                if(--budget.n<0){return;}
                var v=muts[i].target.nodeValue||'';
                if(v.length<=24&&markers[v.trim()]
                   &&candidate(muts[i].target.parentElement)){
                  arm(muts[i].target.parentElement); return;
                }
                continue;
              }
              var added=muts[i].addedNodes;
              for(var j=0;j<added.length;j++){
                var hit=scan(added[j],budget);
                if(hit){arm(hit);return;}
                if(budget.n<=0){return;}
              }
            }
          });
          obs.observe(document.documentElement,
            {childList:true,subtree:true,characterData:true});
        })();
        """
        controller.addUserScript(WKUserScript(source: stuckSend,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Image/video preview: tapping chat media opens the
        // SYSTEM preview (QLPreviewController) instead of the
        // page's own viewer. The page viewer's pinch zoom
        // refreshed mid-gesture (user-reported), and QuickLook
        // gives native zoom/pan/playback and share/save.
        // Trade-off accepted by the user: one item at a time,
        // no swipe to the next.
        // First-tap interception (v1.1.12): video thumbnails
        // needed two taps -- the first opened the page viewer,
        // only the second (on the viewer's <video>) reached
        // QuickLook. The chat thumbnail apparently is not a
        // plain <video>/<img> click target (overlay/poster card,
        // or the viewer opens on an earlier event than click).
        // So: (1) stopPropagation on pointerdown/touchstart/
        // mousedown for matched media (no preventDefault, so
        // scrolling and long-press still work) in case the
        // viewer opens before click; (2) trigger on pointerup
        // tap as well as click; (3) search ancestors deeper
        // for a video containing the tap point, plus media
        // URLs in href/data attributes; (4) if the thumbnail
        // is a poster/play card with no media URL in the DOM,
        // let the page viewer open but hijack it: a one-shot
        // MutationObserver (armed only by that tap, disconnects
        // on success or after 4s) grabs the viewer <video> src,
        // closes the viewer and hands the video to QuickLook.
        // v1.1.13: the viewer flashed for a frame before the
        // hijack closed it, so while armed a temporary style
        // hides any dialog containing a <video> (opacity only,
        // layout/src detection unaffected); removed on success
        // or timeout, restoring the viewer if hijack fails.
        // Event-driven only -- no interval, no standing
        // observer: v1.1.0 heat fix stays intact.
        let imagePreview = """
        (function(){
          if(window.__museliteImagePreview){return;}
          window.__museliteImagePreview=true;
          var busy=false;
          var suppressClickUntil=0;
          var pendingTap=null;
          var hijackObserver=null;
          var hijackStyle=null;
          function post(payload){
            try{
              window.webkit.messageHandlers.museliteImagePreview
                .postMessage(payload);
            }catch(e){}
          }
          function inChrome(el){
            return !!(el&&el.closest&&el.closest(
              'nav,header,aside,footer,form,[role="navigation"]'));
          }
          function rectHas(r,x,y){
            return x>=r.left-8&&x<=r.right+8&&
                   y>=r.top-8&&y<=r.bottom+8;
          }
          function validMedia(media,x,y){
            if(!media||inChrome(media)){return false;}
            var r=media.getBoundingClientRect();
            var isVideo=media.tagName==='VIDEO';
            // Only real content media: avatars, emoji and
            // icons are small; nav/header chrome keeps taps.
            if(isVideo){if(r.width<96||r.height<48){return false;}}
            else if(r.width<72||r.height<72){return false;}
            return rectHas(r,x,y);
          }
          function mediaSrc(media){
            var src=media.currentSrc||media.src||'';
            if(!src&&media.tagName==='VIDEO'){
              var sourceEl=media.querySelector('source');
              src=sourceEl?(sourceEl.src||''):'';
            }
            if(!src){
              src=media.getAttribute('data-src')||
                  media.getAttribute('data-url')||'';
            }
            return src;
          }
          var MEDIA_URL=/\\.(mp4|mov|m4v|webm|jpg|jpeg|png|gif|webp|heic)(\\?|#|$)/i;
          function urlKind(url){
            return /\\.(mp4|mov|m4v|webm)(\\?|#|$)/i.test(url)?
              'video':'image';
          }
          function attrMediaUrl(el){
            if(!el||!el.getAttribute){return '';}
            var names=['href','data-src','data-url','data-video',
              'data-video-src','data-media-src','data-media-url'];
            for(var i=0;i<names.length;i++){
              var v=el.getAttribute(names[i])||'';
              if(v&&MEDIA_URL.test(v)){return v;}
            }
            var style=el.getAttribute('style')||'';
            var m=style.match(/url\\(["']?([^"')]+)["']?\\)/);
            if(m&&MEDIA_URL.test(m[1])){return m[1];}
            return '';
          }
          function labelOf(el){
            if(!el||!el.getAttribute){return '';}
            return (el.getAttribute('aria-label')||'')+' '+
                   (el.getAttribute('title')||'');
          }
          // Returns {src,kind} for a direct hit, {card:true}
          // for a video poster/play card whose URL only exists
          // once the page viewer opens, or null.
          function findMedia(t,x,y){
            if(!t||!t.closest){return null;}
            if(inChrome(t)){return null;}
            // Never steal close/remove buttons (composer
            // attachment X, viewer chrome, ...).
            var btn=t.closest('button,[role="button"],a');
            if(btn&&/close|remove|delete|关闭|删除|移除/i.test(labelOf(btn))){
              return null;
            }
            var direct=t.closest('video')||t.closest('img');
            var card=false;
            var node=t;
            for(var up=0;up<6&&node&&node!==document.body;up++){
              var url=up<=3?attrMediaUrl(node):'';
              if(url){
                var ur=node.getBoundingClientRect();
                if(ur.width>=72&&ur.height>=48&&rectHas(ur,x,y)){
                  return {src:url,kind:urlKind(url)};
                }
              }
              if(/play|video|播放|视频/i.test(labelOf(node))){
                var nr=node.getBoundingClientRect();
                if(nr.width>=96&&nr.height>=48&&rectHas(nr,x,y)){
                  card=true;
                }
              }
              // Search this ancestor for a video under the tap
              // point (play overlays sit beside the <video>).
              // Skip page-sized containers: querySelectorAll
              // there would scan the whole chat on every tap.
              var ar=node.getBoundingClientRect();
              if(ar.height<=window.innerHeight&&
                 ar.width<=window.innerWidth+4&&node.querySelectorAll){
                var videos=node.querySelectorAll('video');
                for(var i=0;i<videos.length&&i<20;i++){
                  if(validMedia(videos[i],x,y)){
                    var vsrc=mediaSrc(videos[i]);
                    if(vsrc){return {src:vsrc,kind:'video'};}
                    card=true;
                  }
                }
              }
              node=node.parentElement;
            }
            if(direct&&validMedia(direct,x,y)){
              var dsrc=mediaSrc(direct);
              if(dsrc&&!card){
                return {src:dsrc,
                        kind:direct.tagName==='VIDEO'?'video':'image'};
              }
              if(direct.tagName==='VIDEO'){card=true;}
              else if(!dsrc&&!card){return null;}
              // Poster <img> inside a play card: fall through
              // to the card hijack instead of previewing the
              // still frame.
            }
            if(!card){
              // Poster card with no play label: duration text
              // plus an svg overlay is a strong video signal.
              node=t;
              for(var u2=0;u2<4&&node&&node!==document.body;u2++){
                var cr=node.getBoundingClientRect();
                if(cr.width>=120&&cr.height>=72&&rectHas(cr,x,y)&&
                   node.querySelector&&node.querySelector('svg')&&
                   /\\d{1,2}:\\d{2}/.test(node.textContent||'')&&
                   (node.textContent||'').trim().length<=40){
                  card=true;break;
                }
                node=node.parentElement;
              }
            }
            return card?{card:true}:null;
          }
          function openPreview(src,kind){
            if(busy||!src){return;}
            busy=true;
            // One-shot unlock in case fetch hangs; not a poll.
            var unlock=setTimeout(function(){busy=false;},15000);
            function done(payload){
              clearTimeout(unlock); busy=false; post(payload);
            }
            if(src.indexOf('data:')===0){
              done({dataUrl:src,src:src,kind:kind});return;
            }
            // Video: hand the URL to native, which streams it
            // to a temp file (data URLs would blow up memory).
            if(kind==='video'&&src.indexOf('blob:')!==0){
              done({src:src,kind:kind});return;
            }
            fetch(src,{credentials:'include',cache:'force-cache'})
              .then(function(resp){
                if(!resp.ok){throw new Error('http '+resp.status);}
                return resp.blob();
              })
              .then(function(blob){
                if(blob.size>(kind==='video'?67108864:26214400)){
                  done({src:src,kind:kind});return;
                }
                var reader=new FileReader();
                reader.onload=function(){
                  done({dataUrl:String(reader.result||''),
                        src:src,kind:kind});
                };
                reader.onerror=function(){done({src:src,kind:kind});};
                reader.readAsDataURL(blob);
              })
              .catch(function(){done({src:src,kind:kind});});
          }
          function closeViewer(video){
            try{
              document.dispatchEvent(new KeyboardEvent('keydown',
                {key:'Escape',code:'Escape',bubbles:true}));
            }catch(e){}
            var root=video.closest(
              '[role="dialog"],[aria-modal="true"],dialog');
            if(!root){
              var n=video;
              for(var i=0;i<8&&n;i++){
                if(window.getComputedStyle(n).position==='fixed'){
                  root=n;break;
                }
                n=n.parentElement;
              }
            }
            if(!root){return;}
            var btns=root.querySelectorAll(
              'button,[role="button"]');
            for(var j=0;j<btns.length;j++){
              if(/close|关闭/i.test(labelOf(btns[j]))){
                btns[j].click();return;
              }
            }
          }
          function viewerRoot(video){
            var root=video.closest(
              '[role="dialog"],[aria-modal="true"],dialog');
            if(root){return root;}
            var n=video;
            for(var i=0;i<8&&n;i++){
              if(window.getComputedStyle(n).position==='fixed'){
                return n;
              }
              n=n.parentElement;
            }
            return video;
          }
          // Hide before closing so removing the armed style
          // cannot flash the viewer for a frame. One-shot
          // restore in case close fails and the (invisible,
          // non-interactive) viewer is still in the DOM.
          function hideViewer(video){
            var root=viewerRoot(video);
            root.style.setProperty('opacity','0','important');
            root.style.setProperty(
              'pointer-events','none','important');
            setTimeout(function(){
              if(document.contains(root)){
                root.style.removeProperty('opacity');
                root.style.removeProperty('pointer-events');
              }
            },1500);
          }
          // One-shot: armed only by a tap on a video card with
          // no DOM URL. Watches for the page viewer's <video>,
          // then hands it to QuickLook and closes the viewer.
          // Disconnects on success or after 4s. No polling.
          // While armed, a temporary style hides video dialogs
          // the moment they are inserted (observer callbacks
          // run before paint), so the viewer never flashes.
          function armViewerHijack(){
            if(busy||hijackObserver){return;}
            var existing=[];
            var pre=document.querySelectorAll('video');
            for(var k=0;k<pre.length;k++){existing.push(pre[k]);}
            hijackStyle=document.createElement('style');
            hijackStyle.textContent=
              '[role="dialog"]:has(video),'+
              '[aria-modal="true"]:has(video),'+
              'dialog:has(video){opacity:0 !important;'+
              'pointer-events:none !important;}';
            (document.head||document.documentElement)
              .appendChild(hijackStyle);
            var timer=setTimeout(stop,4000);
            function stop(){
              clearTimeout(timer);
              if(hijackObserver){hijackObserver.disconnect();}
              hijackObserver=null;
              if(hijackStyle){hijackStyle.remove();}
              hijackStyle=null;
            }
            function check(){
              var videos=document.querySelectorAll('video');
              for(var i=0;i<videos.length;i++){
                var v=videos[i];
                var src=mediaSrc(v);
                if(!src){continue;}
                var r=v.getBoundingClientRect();
                var inDialog=!!v.closest(
                  '[role="dialog"],[aria-modal="true"],dialog');
                if(!inDialog&&r.width<window.innerWidth*0.85){
                  continue;
                }
                if(!inDialog&&existing.indexOf(v)>=0){continue;}
                if(r.width<200&&r.height<150){continue;}
                hideViewer(v);
                closeViewer(v);
                openPreview(src,'video');
                stop();
                return;
              }
            }
            hijackObserver=new MutationObserver(check);
            hijackObserver.observe(document.documentElement,{
              childList:true,subtree:true,
              attributes:true,attributeFilter:['src']});
            check();
          }
          function pointOf(e){
            if(e.touches&&e.touches[0]){
              return {x:e.touches[0].clientX,
                      y:e.touches[0].clientY};
            }
            return {x:e.clientX||0,y:e.clientY||0};
          }
          // Early events: if the page viewer opens on
          // pointerdown/touchstart/mousedown, click
          // interception is too late. stopPropagation only --
          // no preventDefault, so native scrolling and
          // long-press (registered earlier) keep working.
          function onEarly(e){
            var p=pointOf(e);
            var hit=findMedia(e.target,p.x,p.y);
            pendingTap=hit?{hit:hit,x:p.x,y:p.y,
                            t:Date.now()}:null;
            if(!hit){return;}
            if(hit.src){e.stopPropagation();}
            else if(hit.card){armViewerHijack();}
          }
          document.addEventListener('pointerdown',onEarly,true);
          document.addEventListener('touchstart',onEarly,
            {capture:true,passive:true});
          document.addEventListener('mousedown',onEarly,true);
          document.addEventListener('pointerup',function(e){
            var tap=pendingTap;pendingTap=null;
            if(!tap||!tap.hit.src){return;}
            // Tap only: long-press (copy menu) and scroll
            // drags must not open the preview.
            if(Date.now()-tap.t>500||
               Math.abs(e.clientX-tap.x)>12||
               Math.abs(e.clientY-tap.y)>12){
              // Long-press copy / scroll: the click that
              // follows must not open the preview either.
              suppressClickUntil=Date.now()+700;
              return;
            }
            e.preventDefault();
            e.stopPropagation();
            e.stopImmediatePropagation();
            suppressClickUntil=Date.now()+700;
            openPreview(tap.hit.src,tap.hit.kind);
          },true);
          document.addEventListener('click',function(e){
            if(Date.now()<suppressClickUntil){
              e.preventDefault();
              e.stopPropagation();
              e.stopImmediatePropagation();
              return;
            }
            var hit=findMedia(e.target,e.clientX,e.clientY);
            if(!hit){return;}
            if(hit.card&&!hit.src){
              // Let the page viewer open; the hijack watcher
              // takes it from there.
              armViewerHijack();
              return;
            }
            e.preventDefault();
            e.stopPropagation();
            e.stopImmediatePropagation();
            openPreview(hit.src,hit.kind);
          },true);
        })();
        """
        controller.addUserScript(WKUserScript(source: imagePreview,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        // Application Error auto-retry: when the network drops the
        // page shows its own "Application Error / Try again"
        // screen, which needed a manual tap. Auto-click Try again
        // when the network returns (online / visibility / pageshow
        // events, observer reacts only to the error text itself),
        // capped with backoff so a server error cannot loop.
        // No polling. The native error view already auto-reloads
        // on path change / foreground return (configureRecovery).
        let appErrorRetry = """
        (function(){
          if(window.__museliteAppError){return;}
          window.__museliteAppError=true;
          // The page's own "Application Error / Try again" screen (shown
          // when the network drops mid-session) used to need a manual tap.
          // Auto-click Try again once the network is back: driven by the
          // online / visibilitychange / pageshow events and a mutation
          // observer that only reacts to the error text itself. No polling.
          // Retries are capped (and the cap survives reloads via
          // sessionStorage) so a server-side error cannot loop forever.
          var KEY='muselite-app-error-retries';
          var timer=null;
          function loadState(){
            try{
              var raw=sessionStorage.getItem(KEY);
              if(raw){
                var s=JSON.parse(raw);
                if(Date.now()-s.at<180000){return s;}
              }
            }catch(e){}
            return {n:0,at:Date.now()};
          }
          function saveState(s){
            try{sessionStorage.setItem(KEY,JSON.stringify(s));}catch(e){}
          }
          function clearState(){
            try{sessionStorage.removeItem(KEY);}catch(e){}
          }
          function visible(el){
            var r=el.getBoundingClientRect(), cs=getComputedStyle(el);
            return r.width>0&&r.height>0&&cs.display!=='none'
              &&cs.visibility!=='hidden';
          }
          var retryLabels={'Try again':1,'Retry':1,'重试':1,'再试一次':1};
          function isErrorTitle(el){
            var txt=(el.textContent||'').trim();
            return txt==='Application Error'||txt==='应用程序错误';
          }
          function findRetry(){
            // Fast path: the error title as a heading/alert, then
            // the retry button inside its (small) container. The
            // fallback below scans every button and concatenates
            // ancestor textContent -- on a long chat that built
            // huge strings on every pageshow/visibility check.
            var heads=document.querySelectorAll(
              'h1,h2,h3,[role="alert"]');
            for(var h=0;h<heads.length;h++){
              if(!isErrorTitle(heads[h])){continue;}
              var box=heads[h].parentElement, depth=0;
              while(box&&depth<6){
                var cand=box.querySelectorAll(
                  'button,a,[role="button"]');
                for(var c=0;c<cand.length;c++){
                  if(retryLabels[(cand[c].textContent||'').trim()]
                     &&visible(cand[c])){return cand[c];}
                }
                if(box===document.body){break;}
                box=box.parentElement; depth++;
              }
              break;  // fall through to the fallback scan
            }
            var btns=document.querySelectorAll('button,a,[role="button"]');
            for(var i=0;i<btns.length;i++){
              var el=btns[i];
              if(el.childElementCount>2){continue;}
              if(!retryLabels[(el.textContent||'').trim()]){continue;}
              if(!visible(el)){continue;}
              // Must sit inside an Application Error screen, not be some
              // unrelated retry control in the chat UI. The error
              // card is small; never concatenate a big subtree.
              var n=el, depth2=0;
              while(n&&depth2<8){
                if(n.childElementCount<=24){
                  var txt=n.textContent||'';
                  if(txt.indexOf('Application Error')>=0
                     ||txt.indexOf('应用程序错误')>=0){return el;}
                }
                if(n===document.body){break;}
                n=n.parentElement; depth2++;
              }
            }
            return null;
          }
          function schedule(delay){
            if(timer){return;}
            timer=setTimeout(function(){timer=null;retryNow();},delay);
          }
          function retryNow(){
            var btn=findRetry();
            if(!btn){clearState();return;}
            if(!navigator.onLine){return;}   // online event reschedules
            if(document.hidden){return;}     // visibilitychange reschedules
            var s=loadState();
            if(s.n>=5){return;}
            s.n++; s.at=Date.now(); saveState(s);
            btn.click();
            // If the error is still there after the click, back off and
            // try again a few times; the cap above stops any loop.
            schedule(Math.min(30000,3000*Math.pow(2,s.n-1)));
          }
          var lastCheckAt=0;
          function check(){
            var now=Date.now();
            if(now-lastCheckAt<1000){return;}
            lastCheckAt=now;
            if(!findRetry()){return;}
            if(!navigator.onLine){return;}
            schedule(1200);
          }
          window.addEventListener('online',function(){schedule(600);});
          document.addEventListener('visibilitychange',function(){
            if(!document.hidden){check();}
          });
          window.addEventListener('pageshow',check);
          var obs=new MutationObserver(function(muts){
            // Background: skip (visibilitychange above re-checks
            // on return; retryNow also refuses while hidden).
            if(document.hidden){return;}
            var budget=200;
            for(var i=0;i<muts.length;i++){
              // Typing batches land inside the composer; the
              // Application Error card never appears inside an
              // editable. Skip before walking addedNodes and
              // concatenating their textContent per keystroke.
              if(muts[i].target.isContentEditable){continue;}
              var added=muts[i].addedNodes;
              for(var j=0;j<added.length;j++){
                if(--budget<0){return;}
                var n=added[j];
                if(n.nodeType!==1){continue;}
                // Cheap pre-judgement before any textContent:
                // message-content tags and big subtrees are not
                // the (small) error card. textContent on a big
                // added subtree concatenates it all, per streaming
                // chunk -- that was the expensive part, and the
                // old length check ran only after paying it.
                var tag=n.tagName;
                if(tag==='P'||tag==='PRE'||tag==='CODE'||tag==='LI'
                   ||tag==='BLOCKQUOTE'||tag==='TD'||tag==='TH'
                   ||tag==='A'||tag==='BUTTON'||tag==='IMG'
                   ||tag==='SVG'||tag==='INPUT'||tag==='TEXTAREA'){
                  continue;
                }
                if(n.childElementCount>8){
                  // Big wrapper: only a heading/alert title inside
                  // counts (selector scan, no string building).
                  var heads=n.querySelectorAll
                    ?n.querySelectorAll('h1,h2,h3,[role="alert"]'):[];
                  for(var h=0;h<heads.length;h++){
                    if(isErrorTitle(heads[h])){check();return;}
                  }
                  continue;
                }
                var txt=n.textContent||'';
                if(txt.length>3000){continue;}
                if(txt.indexOf('Application Error')>=0
                   ||txt.indexOf('应用程序错误')>=0){
                  check(); return;
                }
              }
            }
          });
          obs.observe(document.documentElement,{childList:true,subtree:true});
          check();
          // Healthy load: forget past retries so a later, unrelated error
          // gets its full allowance. One-shot, not a poll.
          setTimeout(function(){if(!findRetry()){clearState();}},6000);
        })();
        """
        controller.addUserScript(WKUserScript(source: appErrorRetry,
                                              injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true))
        controller.add(WeakScriptMessageHandler(self),
                       name: "museliteRecovery")
        controller.add(WeakScriptMessageHandler(self),
                       name: "museliteImagePreview")
        config.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Native back/forward swipe OFF: muse.ai is an SPA,
        // each side chat is a pushState entry. The native
        // gesture slides a snapshot of the previous page
        // while the SPA simultaneously re-renders it on
        // popstate, so after opening several side chats the
        // left-edge swipe stacked translucent ghost pages
        // (device video 2026-12-21). A plain edge swipe
        // opens the chat-list drawer instead (see
        // edgeBackSwiped); history back cycles side chats.
        webView.allowsBackForwardNavigationGestures = false
        let edgeBack = UIScreenEdgePanGestureRecognizer(
            target: self, action: #selector(edgeBackSwiped(_:)))
        edgeBack.edges = .left
        webView.addGestureRecognizer(edgeBack)
        // Wider catch: thumb often starts a bit in from
        // the edge and the edge recognizer never fires
        // (frame-checked video 2026-12-21: repeated
        // swipes, drawer only after tapping).
        let edgePan = UIPanGestureRecognizer(
            target: self, action: #selector(edgeBackSwiped(_:)))
        edgePan.delegate = self
        webView.addGestureRecognizer(edgePan)
        // No page zoom in the shell: viewport is locked
        // (maximum-scale=1) and the scroll view's own zoom is
        // capped at 1. Image zoom happens in QuickLook.
        webView.scrollView.maximumZoomScale = 1.0
        webView.scrollView.minimumZoomScale = 1.0
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        webView.isOpaque = true
        webView.scrollView.keyboardDismissMode = .interactive
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // Make WKWebView present the same UA as a real Safari tab.
        webView.customUserAgent = nil
        webView.configuration.applicationNameForUserAgent = Self.safariUA
        // Web Inspector only in debug builds; a release shell
        // does not need the inspectable surface (or its cost).
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }
        #endif

        webView.scrollView.refreshControl = refreshControl
        refreshControl.addTarget(self, action: #selector(handleRefresh), for: .valueChanged)

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] web, _ in
            guard let self else { return }
            let p = Float(web.estimatedProgress)
            // No per-tick animation (each one spins up a fresh
            // UIView animation); skip sub-1% deltas entirely.
            if p < 1.0, abs(p - self.progressBar.progress) < 0.01 {
                return
            }
            self.progressBar.setProgress(p, animated: false)
            self.progressBar.isHidden = p >= 1.0
        }
    }

    private func configureChrome() {
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.progressTintColor = UIColor.systemBlue
        progressBar.trackTintColor = .clear
        progressBar.isHidden = true
        view.addSubview(progressBar)
        NSLayoutConstraint.activate([
            progressBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2)
        ])

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardShown(_:)),
            name: UIResponder.keyboardWillShowNotification, object: nil)
    }

    // Belt and braces with applicationSupportsShakeToEdit = false:
    // swallow shake motion events instead of forwarding them.
    override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake { return }
        super.motionEnded(motion, with: event)
    }

    // MARK: - Actions

    private func loadHome() {
        var request = URLRequest(url: Self.homeURL)
        request.timeoutInterval = 45
        webView.load(request)
    }

    /// Left-edge swipe in a side chat = straight back to
    /// the main chat. NOT history back (cycles every side
    /// chat opened, 无限套娃) and NOT the chat-list drawer
    /// either (旁聊不要拉起这个侧边栏 直接返回主聊天,
    /// device 2026-12-21). Route: open the drawer via the
    /// header title pill, then click its 主聊天 row as
    /// soon as it appears (bounded one-shot checks, no
    /// standing poll). Only when no header pill exists
    /// (space/other page) fall back to goBack.
    private var edgeSwipeFired = false

    @objc private func edgeBackSwiped(
        _ gesture: UIPanGestureRecognizer) {
        // Fire mid-swipe once past 40pt, not only on
        // release: short swipes were being dropped.
        if gesture.state == .began { edgeSwipeFired = false }
        guard gesture.state == .changed
                || gesture.state == .ended,
              !edgeSwipeFired else { return }
        let move = gesture.translation(in: view)
        guard move.x > 40, move.x > abs(move.y) else { return }
        edgeSwipeFired = true
        let js = """
        (function(){
          function mainRows(){
            var els=[].slice.call(document.querySelectorAll(
              'button,[role="button"],a,div,span'));
            return els.filter(function(e){
              if((e.textContent||'').trim()!=='主聊天')
                return false;
              var r=e.getBoundingClientRect();
              // Drawer row is wide; a chat message saying
              // 主聊天 is a narrow bubble. Width tells
              // them apart even while the drawer is shut
              // (off-canvas rows keep their layout size).
              return r.width>=120&&r.height>=20&&r.height<=80
                &&r.top>=-10&&r.top<420;
            }).sort(function(a,b){
              var ra=a.getBoundingClientRect();
              var rb=b.getBoundingClientRect();
              return (ra.width*ra.height)-(rb.width*rb.height);
            });
          }
          function clickMain(forceClick){
            var rows=mainRows();
            if(!rows.length)return false;
            // Prefer routing straight to the main chat
            // URL: clicking the row still flashes the
            // drawer open/close (device 2026-12-21).
            // pushState + popstate lets the SPA render
            // the main chat with no drawer involved.
            if(!forceClick){
              var a=rows[0].closest?rows[0].closest('a'):null;
              var href=a?a.getAttribute('href'):null;
              if(href){
                try{
                  var u=new URL(href,location.origin);
                  if(u.origin===location.origin){
                    history.pushState({},'',
                      u.pathname+u.search);
                    window.dispatchEvent(
                      new PopStateEvent('popstate'));
                    return true;
                  }
                }catch(e){}
              }
            }
            rows[0].click();
            return true;
          }
          // In the main chat when the URL path equals the
          // 主聊天 row's href path. Header-pill text is
          // unreliable (avatar/name pill, device
          // 2026-12-21: main-chat swipe cycled back to
          // the side chat, 无限套娃).
          function inMain(){
            var rows=mainRows();
            var path=null;
            if(rows.length){
              var a=rows[0].closest?rows[0].closest('a'):null;
              var href=a?a.getAttribute('href'):null;
              if(href){
                try{
                  path=new URL(href,location.origin)
                    .pathname;
                  localStorage.setItem(
                    'museliteMainPath',path);
                }catch(e){}
              }
            }
            if(!path){
              try{path=localStorage.getItem(
                'museliteMainPath');}catch(e){}
            }
            if(path&&location.pathname===path)return true;
            if(path)return false;
            var head=[].slice.call(document.querySelectorAll(
              'button,[role="button"],a,div,span'));
            for(var h=0;h<head.length;h++){
              var hr=head[h].getBoundingClientRect();
              if(hr.top>=0&&hr.top<130&&hr.left>=40
                 &&hr.width>=90&&hr.width<=340
                 &&(head[h].textContent||'').trim()==='主聊天')
                return true;
            }
            return false;
          }
          function openDrawerThenMain(onlyDrawer){
          var els=[].slice.call(document.querySelectorAll(
            'button,[role="button"],a,div,span'));
          var cand=els.filter(function(e){
            var r=e.getBoundingClientRect();
            var st=window.getComputedStyle(e);
            if(st.display==='none'||st.visibility==='hidden'
               ||st.opacity==='0')return false;
            return r.width>0&&r.height>=28&&r.height<=70
              &&r.top>=0&&r.top<130&&r.left>=40
              &&r.left<window.innerWidth*0.6;
          });
          var opener=null;
          for(var i=0;i<cand.length;i++){
            var e=cand[i];
            var label=((e.getAttribute('aria-label')||'')
              +' '+(e.getAttribute('title')||'')).toLowerCase();
            if(/menu|sidebar|navigation|菜单|侧边|聊天列表/
                .test(label)){opener=e;break;}
          }
          if(!opener){
            var pills=cand.filter(function(e){
              var r=e.getBoundingClientRect();
              var t=(e.textContent||'').trim();
              return r.width>=90&&r.width<=340
                &&e.querySelector('svg')
                &&t.length>0&&t.length<40;
            }).sort(function(a,b){
              var ra=a.getBoundingClientRect();
              var rb=b.getBoundingClientRect();
              return (ra.width*ra.height)-(rb.width*rb.height);
            });
            if(pills.length)opener=pills[0];
          }
          if(!opener)return false;
          opener.click();
          if(onlyDrawer)return true;
          var tries=0;
          var timer=setInterval(function(){
            tries++;
            if(clickMain(true)||tries>=12)clearInterval(timer);
          },150);
          return true;
          }
          // In the main chat, edge swipe opens the drawer
          // (first-open main chat could not pull it up,
          // device 2026-12-21). In a side chat it routes
          // straight to the main chat.
          if(inMain()){
            return openDrawerThenMain(true)?'drawer':'none';
          }
          if(clickMain()){
            setTimeout(function(){
              if(!inMain())openDrawerThenMain();
            },1200);
            return 'main';
          }
          return openDrawerThenMain()?'opening':'none';
        })()
        """
        // No snapshot cover: the overlap frame is the
        // page's own transition animation; let it play
        // naturally (user call 2026-12-21).
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    @objc private func handleRefresh() {
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
        refreshControl.endRefreshing()
    }

    @objc private func keyboardShown(_ note: Notification) {
        // Nothing intrusive: WKWebView handles its own inset. Hook kept for future tuning.
    }

    // MARK: - Connection recovery
    //
    // The page holds a long-lived socket for chat. Backgrounding, a
    // VPN node switch, or Wi-Fi/5G handover can leave it half-open:
    // sends sit at 未确认送达 / 正在尝试发送 forever and only killing
    // the app recovered. The shell previously had no foreground or
    // network handling at all, and did not handle the web content
    // process being terminated. Recovery here is purely event-driven
    // (didBecomeActive, NWPathMonitor, stuck-send marker from the
    // injected script) -- no polling timers, per the v1.1.0 heat fix.

    private func configureRecovery() {
        NotificationCenter.default.addObserver(
            self, selector: #selector(appBackgrounded),
            name: UIApplication.didEnterBackgroundNotification, object: nil)
        // willEnterForeground fires before the return animation
        // completes, so the cover + probe start that much sooner;
        // didBecomeActive is the backstop. handleForegroundReturn
        // consumes backgroundedAt, so the second call is a no-op.
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(appBecameActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.pathChanged(path)
        }
        pathMonitor.start(queue: .main)
    }

    @objc private func appBackgrounded() {
        backgroundedAt = Date()
    }

    @objc private func appWillEnterForeground() {
        handleForegroundReturn()
    }

    @objc private func appBecameActive() {
        handleForegroundReturn()
    }

    private func handleForegroundReturn() {
        if errorView != nil {
            backgroundedAt = nil
            hideError()
            showCoverOverlay()
            loadHome()
            return
        }
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        // Short app switches leave the socket alone; a longer stay
        // in the background is when it (or the whole content
        // process) dies silently. A short switch that still finds
        // a main-frame load running -- e.g. the process was
        // jetsammed and is already reloading -- gets the cover
        // until didFinish, instead of the white page.
        if Date().timeIntervalSince(since) < 30 {
            if webView.isLoading {
                showCoverOverlay()
            }
            return
        }
        // Cover first, probe second: if the page is alive the
        // probe removes the cover within a frame or two; if it is
        // dead or blank, the reload happens underneath it.
        showCoverOverlay()
        kickReconnect()
    }

    private func pathChanged(_ path: NWPath) {
        let interfaces = path.availableInterfaces
            .map { "\($0.type)" }.sorted().joined(separator: ",")
        let signature = "\(path.status)|\(interfaces)"
        let previous = lastPathSignature
        lastPathSignature = signature
        // First callback is the initial state; only real changes
        // (interface switch, unsatisfied -> satisfied) act.
        guard previous != nil, previous != signature else { return }
        guard path.status == .satisfied else { return }
        if errorView != nil {
            hideError()
            showCoverOverlay()
            loadHome()
            return
        }
        guard UIApplication.shared.applicationState == .active else { return }
        kickReconnect()
    }

    /// Nudge the page to retry its socket, and verify the JS engine
    /// is still alive. If evaluateJavaScript never answers, the web
    /// content process is hung or gone while the page still looks
    /// fine -- reload instead of leaving sends dead.
    private func kickReconnect() {
        guard webView.url != nil else {
            showCoverOverlay()
            loadHome()
            return
        }
        // Throttled: a probe/reload just ran, so a cover raised
        // for this return has nothing to wait for.
        guard Date().timeIntervalSince(lastKickAt) > 10 else {
            if !webView.isLoading { hideCoverOverlay() }
            return
        }
        lastKickAt = Date()
        probeGeneration += 1
        let generation = probeGeneration
        // Alive-and-painted check, not just readyState: after a
        // long background stay the process can survive while the
        // SPA remounts to a blank white root, which the old
        // readyState probe happily confirmed as healthy. A real
        // Muse screen (chat, login, space chrome) always has an
        // interactive element; a blank root has none. One bounded
        // selector scan per return, no polling.
        let probe = "window.dispatchEvent(new Event('online'));"
            + "(function(){var b=document.body;if(!b)return 'blank';"
            + "return b.querySelector('textarea,[contenteditable],nav,"
            + "header,main,button,a,input')?'ok':'blank';})()"
        webView.evaluateJavaScript(probe) { [weak self] result, error in
            guard let self, generation == self.probeGeneration else { return }
            self.probeGeneration += 1  // answered: cancel the timeout
            // A reload is already running (content process was
            // terminated and is recovering): keep the cover until
            // didFinish / first paint, do not pile on a second one.
            if self.webView.isLoading { return }
            if error == nil, (result as? String) == "ok" {
                self.hideCoverOverlay()
            } else {
                // JS error (process gone) or a blank root: reload
                // now instead of waiting out the probe timeout.
                self.reloadAfterBlankProbe()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, generation == self.probeGeneration else { return }
            if self.webView.isLoading { return }
            self.reloadPreservingDraft()
        }
    }

    /// Blank/dead page on foreground return. Throttled so a page
    /// that stays blank for a legitimate reason (slow mount on a
    /// bad network) cannot loop reloads on every app switch.
    private func reloadAfterBlankProbe() {
        guard Date().timeIntervalSince(lastBlankReloadAt) > 60 else {
            hideCoverOverlay()
            return
        }
        lastBlankReloadAt = Date()
        reloadPreservingDraft()
    }

    /// Reload, keeping whatever is typed in the composer. The stuck
    /// message itself is not resent -- same as killing the app, which
    /// was the user's only recovery before.
    private func reloadPreservingDraft() {
        // Cover while the reload runs underneath; a
        // no-op if the foreground path already raised one. This
        // also covers stuck-send reloads while active, which
        // used to flash the same white page.
        showCoverOverlay()
        guard webView.url != nil else {
            loadHome()
            return
        }
        var reloaded = false
        let doReload: () -> Void = { [weak self] in
            guard let self, !reloaded else { return }
            reloaded = true
            self.webView.reload()
        }
        let grab = """
        (function(){
          var els=document.querySelectorAll(
            'textarea,[contenteditable="true"],[contenteditable=""]');
          var best='', bestBottom=-1;
          els.forEach(function(el){
            var r=el.getBoundingClientRect();
            if(r.width<100||r.height<20){return;}
            var v=(el.tagName==='TEXTAREA')?el.value:(el.innerText||'');
            if(v&&r.bottom>bestBottom){best=v;bestBottom=r.bottom;}
          });
          return best;
        })();
        """
        webView.evaluateJavaScript(grab) { [weak self] result, _ in
            if let draft = result as? String, !draft.isEmpty {
                self?.pendingDraft = draft
            }
            doReload()
        }
        // JS hung: reload anyway rather than wait forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { doReload() }
    }

    private func restoreDraft(_ draft: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [draft]),
              let json = String(data: data, encoding: .utf8) else { return }
        // Bounded one-shot retries while the composer mounts; stops
        // after 10 tries or once restored. Not a polling loop.
        let js = """
        (function(){
          var draft=\(json)[0];
          var tries=0;
          function attempt(){
            tries++;
            var els=document.querySelectorAll(
              'textarea,[contenteditable="true"],[contenteditable=""]');
            var target=null, bestBottom=-1;
            els.forEach(function(el){
              var r=el.getBoundingClientRect();
              if(r.width>=100&&r.height>=20&&r.bottom>bestBottom){
                target=el;bestBottom=r.bottom;
              }
            });
            if(!target){
              if(tries<10){setTimeout(attempt,500);}
              return;
            }
            var current=(target.tagName==='TEXTAREA')
              ?target.value:(target.innerText||'');
            if(current&&current.trim()){return;}
            target.focus();
            if(target.tagName==='TEXTAREA'){
              var setter=Object.getOwnPropertyDescriptor(
                window.HTMLTextAreaElement.prototype,'value').set;
              setter.call(target,draft);
            }else{
              target.textContent=draft;
            }
            target.dispatchEvent(new InputEvent('input',
              {bubbles:true,inputType:'insertText',data:draft}));
          }
          attempt();
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func showError(_ message: String) {
        guard errorView == nil else { return }
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = UIColor(white: 0.99, alpha: 1)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let icon = UIImageView(image: UIImage(systemName: "wifi.exclamationmark"))
        icon.tintColor = .systemGray2
        icon.contentMode = .scaleAspectFit
        icon.heightAnchor.constraint(equalToConstant: 42).isActive = true

        let label = UILabel()
        label.text = message
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 15)
        label.textColor = .secondaryLabel

        let button = UIButton(type: .system)
        button.setTitle("Retry", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        button.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(button)
        container.addSubview(stack)
        view.addSubview(container)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 40),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -40)
        ])
        errorView = container
    }

    private func hideError() {
        errorView?.removeFromSuperview()
        errorView = nil
    }

    @objc private func retryTapped() {
        hideError()
        loadHome()
    }

    /// Open the page's usage view. muse.ai web settings has no
    /// bookmarkable URL -- it is a dialog opened from the menu --
    /// and the settings list itself has no usage card (verified on
    /// device); usage sits one level deeper under 通用/General.
    /// So drive the page UI in a chain: bottom-nav menu -> 设置 ->
    /// 通用 -> usage/subscription row. Purely additive clicks; if
    /// any step is not found the user is left on that layer,
    /// nothing is navigated away. Each tap is verified against
    /// the next layer actually appearing and re-tapped a bounded
    /// number of times if it was swallowed (first-open sheet
    /// animation / page load; verified on device 2026-12-17).
    private func openUsageSettings() {
        let js = """
        (function(){
          if(document.activeElement&&document.activeElement.blur){
            document.activeElement.blur();
          }
          function visible(el){
            var r=el.getBoundingClientRect(), cs=getComputedStyle(el);
            return r.width>0&&r.height>0&&cs.display!=='none'
              &&cs.visibility!=='hidden';
          }
          function tap(el){
            var r=el.getBoundingClientRect();
            var x=r.left+r.width/2, y=r.top+r.height/2;
            ['pointerdown','mousedown','pointerup','mouseup','click']
              .forEach(function(type){
                el.dispatchEvent(new MouseEvent(type,{
                  bubbles:true,cancelable:true,clientX:x,clientY:y}));
              });
          }
          // Is this element inside a sheet/dialog overlay (the
          // 标签页 menu, the settings list, 通用), as opposed to
          // chat content behind it? Chat text pollutes every
          // marker word: a conversation about 额度 contains
          // exact-text 额度 elements, which made the checks
          // below report "already in 通用" before 设置 was ever
          // tapped, so quota did nothing in that side chat
          // while working in the main chat (verified on
          // device 2026-12-18).
          function inSheet(el){
            if(el.closest&&el.closest(
                '[role="dialog"],[role="menu"],[aria-modal="true"]')){
              return true;
            }
            var vw=window.innerWidth, vh=window.innerHeight;
            var n=el.parentElement, depth=0;
            while(n&&n!==document.body&&depth<14){
              var cs=getComputedStyle(n);
              if(cs.position==='fixed'||cs.position==='absolute'){
                var r=n.getBoundingClientRect();
                if(r.width>=vw*0.5&&r.height>=160
                    &&!(r.width>=vw*0.98&&r.height>=vh*0.98)){
                  return true;
                }
              }
              n=n.parentElement; depth++;
            }
            return false;
          }
          // Smallest visible element whose own text is exactly
          // `text`. Sheet elements win over chat content, then
          // fully-in-viewport over off-screen duplicates (kept
          // mounted behind the sheet, they swallow taps).
          // With sheetOnly, chat content never counts at all:
          // that is what the layer markers below use.
          function byText(text,sheetOnly){
            var best=null, bestArea=Infinity;
            var bestIn=null, bestInArea=Infinity;
            var bestSheet=null, bestSheetArea=Infinity;
            var vh=window.innerHeight, vw=window.innerWidth;
            var all=document.body.querySelectorAll('*');
            for(var i=0;i<all.length;i++){
              var el=all[i];
              if(el.children.length>2){continue;}
              if((el.textContent||'').trim()!==text){continue;}
              if(!visible(el)){continue;}
              var r=el.getBoundingClientRect(), area=r.width*r.height;
              var sheet=inSheet(el);
              if(sheetOnly&&!sheet){continue;}
              if(area<bestArea){bestArea=area;best=el;}
              if(r.top>=0&&r.bottom<=vh&&r.left>=0&&r.right<=vw){
                if(area<bestInArea){bestInArea=area;bestIn=el;}
                if(sheet&&area<bestSheetArea){
                  bestSheetArea=area;bestSheet=el;
                }
              }
            }
            return bestSheet||bestIn||best;
          }
          // One DOM pass for the whole marker set, not one pass
          // per word: this runs every 150ms while a layer is
          // loading, and a long chat has thousands of elements.
          // Same result as checking each word in turn; the
          // verified re-tap logic is untouched.
          function anyText(texts,sheetOnly){
            var want={};
            for(var i=0;i<texts.length;i++){want[texts[i]]=true;}
            var all=document.body.querySelectorAll('*');
            for(var j=0;j<all.length;j++){
              var el=all[j];
              if(el.children.length>2){continue;}
              if(!want[(el.textContent||'').trim()]){continue;}
              if(!visible(el)){continue;}
              if(sheetOnly&&!inSheet(el)){continue;}
              return true;
            }
            return false;
          }
          function tapRow(texts,sheetOnly){
            for(var i=0;i<texts.length;i++){
              var row=byText(texts[i],sheetOnly);
              if(row){
                tap(row.closest('a,button,[role="button"]')||row);
                return true;
              }
            }
            return false;
          }
          // Poll for a row and tap it, but do not assume the tap
          // landed: on first open the settings sheet is still
          // animating and its page chunk still loading, so a tap
          // can be swallowed (verified on device: quota landed
          // on the settings list, needed a manual 通用 tap, and
          // only worked one-tap afterwards). When `isDone` is
          // given, keep checking it and re-tap at most every
          // ~750ms until it holds. One-shot and bounded (~4.5s);
          // nothing keeps running after success or timeout, so
          // the no-standing-polling heat rule is untouched.
          // Without `isDone` this is the old single-tap poll.
          function pollTap(texts,next,isDone,sheetOnly){
            var tries=0, lastTap=-99, tapped=false;
            var timer=setInterval(function(){
              tries++;
              if(isDone&&isDone()){
                clearInterval(timer);
                if(next){setTimeout(next,350);}
                return;
              }
              if(tries-lastTap>=5&&tapRow(texts,sheetOnly)){
                lastTap=tries;
                tapped=true;
                if(!isDone){
                  clearInterval(timer);
                  if(next){setTimeout(next,350);}
                  return;
                }
              }
              if(tries>=30){
                clearInterval(timer);
                // Proceed anyway after a tap: the next layer may
                // be showing without a marker isDone recognises
                // (e.g. settings remembered 通用). If no tap was
                // ever made, stay on the layer reached.
                if(tapped&&next){next();}
              }
            },150);
          }
          var usageTexts=['用量','订阅','额度','计划','Usage',
            'Subscription','Plan','Credits','Billing'];
          // Rows that exist only on the settings list itself.
          var listTexts=['浏览器','连接器','钱包','数据控制',
            'Browser','Connectors','Wallet','Data controls'];
          // Layer markers count sheet content only; the same
          // words inside chat messages must not fake a layer.
          function settingsOpen(){
            return anyText(['通用','General'].concat(listTexts)
              .concat(usageTexts),true);
          }
          var sawList=false;
          function generalOpen(){
            if(anyText(listTexts,true)){sawList=true;return false;}
            if(anyText(usageTexts,true)){return true;}
            // The list was showing and its rows are gone: the
            // tap landed and 通用 replaced it (its usage card
            // may carry no exact usage/plan row text).
            return sawList;
          }
          // Settings list has no usage card (verified on device):
          // it is one level deeper, under 通用/General. Chain:
          // 设置 -> 通用 -> usage/subscription row, so the user
          // lands on the usage percentage directly.
          function afterSettings(){
            pollTap(['通用','General'],function(){
              // Sheet only: never tap a 额度 word in chat text.
              pollTap(usageTexts,null,null,true);
            },generalOpen);
          }
          if(byText('设置',true)||byText('Settings',true)){
            pollTap(['设置','Settings'],afterSettings,settingsOpen);
            return 'already-open';
          }
          // Bottom tab bar: fixed/absolute, full-width, short, flush
          // with the viewport bottom, no text input inside. Its last
          // tappable item is the menu (≡) that opens the sheet holding
          // 设置. Same structural match as the keyboard-hide script.
          function menuButton(){
            var vh=window.innerHeight, vw=window.innerWidth, found=null;
            var all=document.body.querySelectorAll('*');
            for(var i=0;i<all.length;i++){
              var el=all[i], cs=getComputedStyle(el);
              if(cs.position!=='fixed'&&cs.position!=='absolute'){continue;}
              if(!visible(el)){continue;}
              var r=el.getBoundingClientRect();
              if(r.height<36||r.height>96||r.width<vw*0.8){continue;}
              if(Math.abs(r.bottom-vh)>4){continue;}
              if(el.querySelector('textarea,input,[contenteditable]')){continue;}
              var taps=el.querySelectorAll('a,button,[role="button"],svg');
              if(taps.length<3){continue;}
              found=taps[taps.length-1];
            }
            return found;
          }
          var menu=menuButton();
          if(!menu){return 'no-menu';}
          tap(menu.closest('a,button,[role="button"]')||menu);
          pollTap(['设置','Settings'],afterSettings,settingsOpen);
          return 'menu-tapped';
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func openExternally(_ url: URL) {
        // User-selectable (native settings, persisted in
        // UserDefaults; default Safari app):
        //  - .safari: hand the URL to iOS, which opens it in Safari
        //    (or the default browser / a universal-link app such as
        //    GitHub). iOS offers no API to force Safari specifically.
        //  - .inApp: SFSafariViewController sheet inside MuseLite.
        // Non-web schemes (tel:/mailto:) always leave the app.
        let scheme = (url.scheme ?? "").lowercased()
        if ExternalLinkMode.current == .inApp
            && (scheme == "http" || scheme == "https") {
            let safari = SFSafariViewController(url: url)
            safari.preferredControlTintColor = .systemBlue
            present(safari, animated: true)
            return
        }
        if UIApplication.shared.canOpenURL(url) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    private func openNativeSettings() {
        let settings = ExternalLinkSettingsViewController()
        settings.onStuckRecoveryToggle = { [weak self] enabled in
            self?.webView.evaluateJavaScript(
                "window.__museliteStuckOff=\(enabled ? "false" : "true")",
                completionHandler: nil)
        }
        let nav = UINavigationController(rootViewController: settings)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
            sheet.preferredCornerRadius = 28
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
        present(nav, animated: true)
    }
}

// MARK: - WKNavigationDelegate

extension RootViewController: UIGestureRecognizerDelegate {
    // Wide edge pan only starts within 36pt of the left
    // edge moving right; elsewhere scrolling wins.
    func gestureRecognizerShouldBegin(
        _ gestureRecognizer: UIGestureRecognizer) -> Bool {
        let start = gestureRecognizer.location(in: view)
        guard start.x < 36 else { return false }
        if let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let v = pan.velocity(in: view)
            return v.x > abs(v.y)
        }
        return true
    }
}

extension RootViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // First paint check: after two frames, if the page has
        // painted a real screen (interactive element present --
        // a blank SPA root has children but nothing to show),
        // drop the cover and let the page's own loading UI show.
        // didFinish is the fallback if this never confirms.
        guard coverOverlay != nil else { return }
        webView.callAsyncJavaScript(
            "await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));"
            + "return !!(document.body && document.body.querySelector("
            + "'textarea,[contenteditable],nav,header,main,button,a,input'));",
            arguments: [:], in: nil, in: .page
        ) { [weak self] result in
            if case .success(let value) = result,
               (value as? Bool) == true {
                self?.hideCoverOverlay()
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hideCoverOverlay()
        hideError()
        progressBar.isHidden = true
        if let draft = pendingDraft, !draft.isEmpty {
            pendingDraft = nil
            restoreDraft(draft)
        }
    }

    // The web content process was killed (jetsam in background, crash).
    // Without this the page stays frozen on screen and sends go
    // nowhere until the app is killed manually.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Cover the reload: without it this is exactly the
        // bare white screen seen on foreground return.
        showCoverOverlay()
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFailure(error)
    }

    private func handleFailure(_ error: Error) {
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return }
        hideCoverOverlay()
        progressBar.isHidden = true
        showError("Couldn't reach Muse.\nCheck your connection and try again.")
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download); return
        }
        let host = (url.host ?? "").lowercased()
        let isMuse = Self.isMuseHost(host)
        let isAuthHelper = host.hasSuffix("facebook.com") || host.hasSuffix("fbcdn.net")
            || host.hasSuffix("instagram.com") || host.hasSuffix("apple.com")
            || host.hasSuffix("google.com") || host.hasSuffix("gstatic.com")
        let sourceHost = (navigationAction.sourceFrame.request.url?.host ?? "").lowercased()
        let sourceIsMuse = Self.isMuseHost(sourceHost)

        let scheme = (url.scheme ?? "").lowercased()
        // Spaces/artifacts render in iframes that may use blob:/data: URLs
        // or a non-muse.ai hosting domain. Never bounce those to Safari:
        // cancelling here is what made every space show 无法加载此空间.
        if scheme == "blob" || scheme == "data" || scheme == "about" {
            decisionHandler(.allow); return
        }
        if scheme != "http" && scheme != "https" {
            // tel:/mailto: etc. only leave the app on a real user tap;
            // programmatic ones are dropped instead of hijacking the UI.
            if navigationAction.navigationType == .linkActivated {
                openExternally(url)
            }
            decisionHandler(.cancel); return
        }
        // A link the user actually tapped that leaves the current
        // site goes to Safari, even when it targets the same frame
        // (no target=_blank): otherwise a GitHub link in chat or a
        // space loads inside the shell and replaces muse.ai.
        // Same-host taps stay in-app (a space navigating its own
        // pages), and auth helpers stay in-app so login keeps its
        // cookies. Downloads were handled above.
        if navigationAction.navigationType == .linkActivated
            && !isMuse && !isAuthHelper && host != sourceHost {
            openExternally(url)
            decisionHandler(.cancel); return
        }
        // Connector OAuth (Gmail etc.) blanks inside WKWebView: Google
        // blocks embedded-webview sign-in. Hand the connect flow to
        // SFSafariViewController instead; the connection is server-side
        // account state, so no cookie needs to come back here.
        let path = url.path.lowercased()
        if navigationAction.targetFrame?.isMainFrame == true
            && ((isMuse && (path.contains("/connectors/connect/")
                            || path.contains("/connect/")))
                || host == "accounts.google.com") {
            let safari = SFSafariViewController(url: url)
            // The connect flow often arrives inside the popup sheet;
            // presenting from root while that sheet is up fails
            // silently and leaves the popup blank. Dismiss it first.
            if let popup = popupController {
                popupController = nil
                popup.dismiss(animated: false) { [weak self] in
                    DispatchQueue.main.async {
                        self?.present(safari, animated: true)
                    }
                }
            } else if let top = presentedViewController {
                top.present(safari, animated: true)
            } else {
                present(safari, animated: true)
            }
            decisionHandler(.cancel); return
        }
        if isMuse || isAuthHelper || navigationAction.targetFrame != nil {
            decisionHandler(.allow); return
        }
        // New-window navigation to a non-muse host: only a user-tapped
        // external link goes to Safari. Anything the muse.ai page itself
        // opens programmatically (spaces, artifact hosts) stays in-app.
        if sourceIsMuse && navigationAction.navigationType != .linkActivated {
            decisionHandler(.allow); return
        }
        openExternally(url)
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        // Files the web view cannot render (attachments etc.) become downloads.
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .download)
    }

    func webView(_ webView: WKWebView,
                 navigationAction: WKNavigationAction,
                 didBecome download: WKDownload) {
        download.delegate = self
        observeDownloadProgress(download)
    }

    func webView(_ webView: WKWebView,
                 navigationResponse: WKNavigationResponse,
                 didBecome download: WKDownload) {
        download.delegate = self
        observeDownloadProgress(download)
    }

    private func observeDownloadProgress(_ download: WKDownload) {
        progressBar.isHidden = false
        progressBar.setProgress(0, animated: false)
        let key = ObjectIdentifier(download)
        downloadObservations[key] = download.progress.observe(\.fractionCompleted, options: [.new]) { [weak self] progress, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let p = Float(progress.fractionCompleted)
                if p < 1.0, abs(p - self.progressBar.progress) < 0.01 {
                    return
                }
                self.progressBar.setProgress(p, animated: false)
            }
        }
    }
}

// MARK: - WKDownloadDelegate

extension RootViewController: WKDownloadDelegate {

    func download(_ download: WKDownload,
                  decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let name = (suggestedFilename as NSString).lastPathComponent
        let filename = name.isEmpty ? "download" : name
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseLiteDownloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            completionHandler(nil)
            return
        }
        let destination = dir.appendingPathComponent(filename)
        downloadDestinations[ObjectIdentifier(download)] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        downloadObservations[key]?.invalidate()
        downloadObservations[key] = nil
        progressBar.isHidden = true
        guard let destination = downloadDestinations.removeValue(forKey: key) else { return }
        let activity = UIActivityViewController(activityItems: [destination], applicationActivities: nil)
        if let pop = activity.popoverPresentationController {
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 60, width: 1, height: 1)
        }
        activity.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(
                at: destination.deletingLastPathComponent())
        }
        present(activity, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        downloadObservations[key]?.invalidate()
        downloadObservations[key] = nil
        downloadDestinations[key] = nil
        progressBar.isHidden = true
        let alert = UIAlertController(title: "下载失败",
                                      message: error.localizedDescription,
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - WKUIDelegate

extension RootViewController: WKUIDelegate {

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            let host = (url.host ?? "").lowercased()
            let scheme = (url.scheme ?? "").lowercased()
            let isMuse = Self.isMuseHost(host)
                || host.hasSuffix("facebook.com") || host.hasSuffix("fbcdn.net")
                || host.hasSuffix("instagram.com") || host.hasSuffix("apple.com")
                || host.hasSuffix("google.com") || host.hasSuffix("gstatic.com")
            let sourceHost = (navigationAction.sourceFrame.request.url?.host ?? "").lowercased()
            let sourceIsMuse = Self.isMuseHost(sourceHost)
            // Spaces may window.open() a blob:/data: URL or an artifact
            // hosting domain from the muse.ai page; load those in the
            // current web view instead of dropping them into Safari.
            // A space opening its own host stays in-app too. Anything
            // else -- a tapped GitHub link, say -- leaves the app and
            // opens in Safari via openExternally.
            if scheme == "blob" || scheme == "data" || scheme == "about"
                || (!host.isEmpty && host == sourceHost)
                || (sourceIsMuse && navigationAction.navigationType != .linkActivated
                    && !isMuse) {
                webView.load(navigationAction.request)
                return nil
            }
            if isMuse {
                // Real popup for OAuth/connect flows (Gmail
                // connect went blank 2026-12-23): loading
                // auth into the main web view kills the
                // opener page the flow posts back to.
                let popup = WKWebView(frame: .zero,
                                      configuration: configuration)
                popup.navigationDelegate = self
                popup.uiDelegate = self
                popup.customUserAgent = Self.safariUA
                let holder = UIViewController()
                holder.view.backgroundColor = .systemBackground
                popup.translatesAutoresizingMaskIntoConstraints = false
                holder.view.addSubview(popup)
                NSLayoutConstraint.activate([
                    popup.topAnchor.constraint(
                        equalTo: holder.view.safeAreaLayoutGuide.topAnchor),
                    popup.bottomAnchor.constraint(
                        equalTo: holder.view.bottomAnchor),
                    popup.leadingAnchor.constraint(
                        equalTo: holder.view.leadingAnchor),
                    popup.trailingAnchor.constraint(
                        equalTo: holder.view.trailingAnchor)
                ])
                let close = UIButton(type: .system)
                close.setTitle("关闭", for: .normal)
                close.translatesAutoresizingMaskIntoConstraints = false
                close.addAction(UIAction { [weak self] _ in
                    self?.popupController?.dismiss(animated: true)
                    self?.popupController = nil
                }, for: .touchUpInside)
                holder.view.addSubview(close)
                NSLayoutConstraint.activate([
                    close.topAnchor.constraint(
                        equalTo: holder.view.safeAreaLayoutGuide.topAnchor,
                        constant: 4),
                    close.trailingAnchor.constraint(
                        equalTo: holder.view.trailingAnchor, constant: -16)
                ])
                holder.modalPresentationStyle = .pageSheet
                popupController = holder
                present(holder, animated: true)
                return popup
            }
            openExternally(url)
        }
        return nil
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView !== self.webView {
            popupController?.dismiss(animated: true)
            popupController = nil
        }
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView,
                 requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        // Grant muse.ai directly. With .prompt the page got a
        // denial with no system dialog and showed "allow the
        // microphone in your browser site settings" -- settings
        // a shell app does not have (verified on device); the
        // user had to enable the mic in iOS Settings by hand.
        // App-level TCC still prompts on first use and stays
        // revocable in iOS Settings; other origins get nothing.
        // Exact hosts only, not every *.muse.ai subdomain.
        let trusted = origin.host == "muse.ai"
            || origin.host == "www.muse.ai"
        decisionHandler(trusted ? .grant : .deny)
    }

    @available(iOS 18.4, *)
    func webView(_ webView: WKWebView,
                 runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        // Floating card menu instead of the system action sheet.
        let menu = AttachMenuView()
        menu.onSelect = { [weak self] choice in
            guard let self, let choice else { completionHandler(nil); return }
            switch choice {
            case .camera:
                guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
                    completionHandler(nil); return
                }
                let picker = UIImagePickerController()
                picker.sourceType = .camera
                let delegate = CameraPickerDelegate { urls in completionHandler(urls) }
                objc_setAssociatedObject(picker, &cameraPickerKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                picker.delegate = delegate
                self.present(picker, animated: true)
            case .photos:
                var config = PHPickerConfiguration(photoLibrary: .shared())
                config.selectionLimit = parameters.allowsMultipleSelection ? 0 : 1
                config.filter = .any(of: [.images, .videos])
                let picker = PHPickerViewController(configuration: config)
                let delegate = PhotoPickerDelegate { urls in completionHandler(urls) }
                objc_setAssociatedObject(picker, &photoPickerKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                picker.delegate = delegate
                self.present(picker, animated: true)
            case .files:
                // .data covers every file type (incl. .py and other
                // source/text files that .item left greyed out), and
                // asCopy hands us a copy inside our own container
                // instead of a security-scoped in-place URL that
                // WKWebView cannot read.
                let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: true)
                picker.allowsMultipleSelection = parameters.allowsMultipleSelection
                let delegate = DocumentPickerDelegate { urls in completionHandler(urls) }
                objc_setAssociatedObject(picker, &documentPickerKey, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                picker.delegate = delegate
                self.present(picker, animated: true)
            case .quota:
                // Not a file pick: cancel the open panel, then open the
                // page's own Settings (usage/subscription card lives
                // there). Web settings is a dialog, not a URL, so this
                // drives the page UI instead of navigating.
                completionHandler(nil)
                self.openUsageSettings()
            case .settings:
                // Not a file pick either: cancel the open panel,
                // then show the native settings sheet.
                completionHandler(nil)
                self.openNativeSettings()
            }
        }
        menu.show(in: view)
    }
}

// MARK: - Script messages (stuck-send recovery, image preview)

extension RootViewController: WKScriptMessageHandler {

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "museliteImagePreview" {
            handleImagePreviewMessage(message.body)
            return
        }
        guard message.name == "museliteRecovery" else { return }
        // Reload at most once per 45s: the old 5-minute
        // throttle swallowed the second stuck upload right
        // after a recovery refresh (device 2026-12-21).
        guard Date().timeIntervalSince(lastStuckReloadAt) > 45 else { return }
        lastStuckReloadAt = Date()
        reloadPreservingDraft()
    }

    // MARK: System image/video preview (QLPreviewController)

    /// Payload from the injected click interceptor: either a
    /// dataUrl fetched in page context (cookies included), or a
    /// bare src to download natively as fallback.
    private func handleImagePreviewMessage(_ body: Any) {
        guard presentedViewController == nil, !previewFetchInFlight,
              let dict = body as? [String: Any] else { return }
        if let dataUrl = dict["dataUrl"] as? String,
           let parsed = Self.decodeDataURL(dataUrl) {
            presentSystemPreview(data: parsed.data, fileExtension: parsed.ext)
            return
        }
        guard let src = dict["src"] as? String,
              let url = URL(string: src),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return }
        downloadAndPreview(url, kind: dict["kind"] as? String ?? "image")
    }

    private static func decodeDataURL(_ dataUrl: String) -> (data: Data, ext: String)? {
        guard dataUrl.hasPrefix("data:"),
              let comma = dataUrl.firstIndex(of: ",") else { return nil }
        let header = String(dataUrl[dataUrl.index(dataUrl.startIndex, offsetBy: 5)..<comma])
        let payload = String(dataUrl[dataUrl.index(after: comma)...])
        let mime = header.split(separator: ";").first.map(String.init) ?? ""
        let data: Data?
        if header.contains("base64") {
            data = Data(base64Encoded: payload)
        } else {
            data = payload.removingPercentEncoding?.data(using: .utf8)
        }
        guard let data, !data.isEmpty else { return nil }
        return (data, fileExtension(forMime: mime))
    }

    private static func fileExtension(forMime mime: String) -> String {
        switch mime.lowercased() {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        case "image/avif": return "avif"
        case "image/bmp": return "bmp"
        case "image/tiff": return "tiff"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/webm": return "webm"
        case "video/x-m4v": return "m4v"
        default:
            if let type = UTType(mimeType: mime),
               let ext = type.preferredFilenameExtension {
                return ext
            }
            return "jpg"
        }
    }

    /// Fallback when the page-side fetch failed (CORS etc.):
    /// download natively, replaying the web view's cookies for
    /// the image host so authenticated CDN URLs still work.
    private func downloadAndPreview(_ url: URL, kind: String) {
        previewFetchInFlight = true
        progressBar.isHidden = false
        progressBar.setProgress(0.3, animated: true)
        webView.configuration.websiteDataStore.httpCookieStore
            .getAllCookies { [weak self] cookies in
                guard let self else { return }
                var request = URLRequest(url: url)
                request.timeoutInterval = kind == "video" ? 120 : 30
                let host = (url.host ?? "").lowercased()
                let matching = cookies.filter { cookie in
                    let domain = cookie.domain.lowercased()
                        .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    return host == domain || host.hasSuffix("." + domain)
                }
                if !matching.isEmpty {
                    let header = matching
                        .map { "\($0.name)=\($0.value)" }
                        .joined(separator: "; ")
                    request.setValue(header, forHTTPHeaderField: "Cookie")
                }
                // downloadTask streams to disk: videos can be
                // tens of MB, dataTask would hold them in RAM.
                URLSession.shared.downloadTask(with: request) { [weak self] tmp, response, _ in
                    // tmp is deleted when this handler returns;
                    // move it out first, on this queue.
                    var moved: URL?
                    if let tmp {
                        let keep = FileManager.default.temporaryDirectory
                            .appendingPathComponent("MuseLitePreview", isDirectory: true)
                            .appendingPathComponent(UUID().uuidString, isDirectory: true)
                        if (try? FileManager.default.createDirectory(
                                at: keep, withIntermediateDirectories: true)) != nil {
                            let dest = keep.appendingPathComponent("download")
                            if (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil {
                                moved = dest
                            }
                        }
                    }
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.previewFetchInFlight = false
                        self.progressBar.isHidden = true
                        guard self.presentedViewController == nil,
                              let moved,
                              let http = response as? HTTPURLResponse,
                              (200..<300).contains(http.statusCode) else {
                            if let moved {
                                try? FileManager.default.removeItem(
                                    at: moved.deletingLastPathComponent())
                            }
                            self.showPreviewFailure()
                            return
                        }
                        let mime = http.mimeType ?? ""
                        let ext = (mime.hasPrefix("image/") || mime.hasPrefix("video/"))
                            ? Self.fileExtension(forMime: mime)
                            : (url.pathExtension.isEmpty
                                ? (kind == "video" ? "mp4" : "jpg")
                                : url.pathExtension)
                        let file = moved.deletingLastPathComponent()
                            .appendingPathComponent("preview.\(ext)")
                        do {
                            try FileManager.default.moveItem(at: moved, to: file)
                        } catch {
                            self.showPreviewFailure()
                            return
                        }
                        self.previewItemURL = file
                        let preview = QLPreviewController()
                        preview.dataSource = self
                        preview.delegate = self
                        self.present(preview, animated: true)
                    }
                }.resume()
            }
    }

    private func presentSystemPreview(data: Data, fileExtension ext: String) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseLitePreview", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("preview.\(ext)")
            try data.write(to: file, options: .atomic)
            previewItemURL = file
        } catch {
            showPreviewFailure()
            return
        }
        let preview = QLPreviewController()
        preview.dataSource = self
        preview.delegate = self
        present(preview, animated: true)
    }

    private func showPreviewFailure() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: "预览失败",
                                      message: "没能拿到这个文件，稍后再试。",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "好", style: .default))
        present(alert, animated: true)
    }
}

// MARK: - QLPreviewController

extension RootViewController: QLPreviewControllerDataSource,
                              QLPreviewControllerDelegate {

    func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
        previewItemURL == nil ? 0 : 1
    }

    func previewController(_ controller: QLPreviewController,
                           previewItemAt index: Int) -> QLPreviewItem {
        // NSURL conforms to QLPreviewItem via previewItemURL.
        (previewItemURL ?? URL(fileURLWithPath: "/")) as NSURL
    }

    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        if let url = previewItemURL {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        previewItemURL = nil
    }
}

/// WKUserContentController retains its message handlers; the view
/// controller retains the web view, so registering it directly would
/// cycle. This weak wrapper breaks that.
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController,
                                        didReceive: message)
    }
}

private var documentPickerKey: UInt8 = 0

final class DocumentPickerDelegate: NSObject, UIDocumentPickerDelegate {
    /// Upload copies go in one named tmp subdir so launch
    /// cleanup can reclaim them (see cleanStaleTempDirs).
    static func uploadTempURL(name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuseLiteUploads", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(UUID().uuidString + "-" + name)
    }

    private let completion: ([URL]?) -> Void
    init(_ completion: @escaping ([URL]?) -> Void) { self.completion = completion }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        // Copy into our temporary directory (same as the photo
        // picker) so WKWebView gets plain file URLs it can read;
        // passing security-scoped URLs through left uploads
        // silently failing after tapping Open.
        var copies: [URL] = []
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let dest = Self.uploadTempURL(name: url.lastPathComponent)
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                copies.append(dest)
            } catch {
                // Fall back to the picked URL itself rather than
                // dropping the file entirely.
                copies.append(url)
            }
        }
        completion(copies.isEmpty ? nil : copies)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        completion(nil)
    }
}

private var photoPickerKey: UInt8 = 0

final class PhotoPickerDelegate: NSObject, PHPickerViewControllerDelegate {
    private let completion: ([URL]?) -> Void
    init(_ completion: @escaping ([URL]?) -> Void) { self.completion = completion }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { completion(nil); return }
        let group = DispatchGroup()
        // Keep the user's selection order even though loads
        // finish out of order.
        var slots: [URL?] = Array(repeating: nil, count: results.count)
        let lock = NSLock()
        for (index, result) in results.enumerated() {
            group.enter()
            load(result.itemProvider) { url in
                lock.lock(); slots[index] = url; lock.unlock()
                group.leave()
            }
        }
        group.notify(queue: .main) { [completion] in
            let urls = slots.compactMap { $0 }
            completion(urls.isEmpty ? nil : urls)
        }
    }

    /// Load one picked asset, trying representations in order
    /// until one yields a real file. The old code tried only
    /// the first registered type and silently dropped the
    /// asset when that load failed (verified on device:
    /// restored photos and photos shot while cabled to a PC
    /// would not upload, ever, while retakes worked), and it
    /// handed WKWebView the destination URL even when the
    /// copy had failed. Original representation first, so
    /// quality is untouched when it works; fallbacks only
    /// run after a failure. No compression or transcoding
    /// is forced on videos.
    private func load(_ provider: NSItemProvider,
                      finish: @escaping (URL?) -> Void) {
        let registered = provider.registeredTypeIdentifiers
        func conforms(_ id: String, _ type: UTType) -> Bool {
            UTType(id)?.conforms(to: type) ?? false
        }
        // A Live Photo carries a paired movie; never let it be
        // classified as a plain video.
        let isLivePhoto = registered.contains {
            $0.hasPrefix("com.apple.live-photo")
        }
        let isVideo = !isLivePhoto && (registered.first.map {
            conforms($0, .movie) || conforms($0, .video)
        } ?? false)
        var candidates: [String] = []
        func add(_ id: String) {
            if !candidates.contains(id) { candidates.append(id) }
        }
        if isVideo {
            registered.filter {
                conforms($0, .movie) || conforms($0, .video)
            }.forEach(add)
            [UTType.mpeg4Movie, .quickTimeMovie, .movie]
                .forEach { add($0.identifier) }
        } else {
            // Image types only: this also skips a Live Photo's
            // bundle/package representation if it comes first.
            registered.filter { conforms($0, .image) }.forEach(add)
            [UTType.jpeg, .png, .heic, .heif, .image]
                .forEach { add($0.identifier) }
        }
        if candidates.isEmpty { registered.forEach(add) }
        loadFile(provider, candidates: candidates, index: 0,
                 isVideo: isVideo, finish: finish)
    }

    private func loadFile(_ provider: NSItemProvider,
                          candidates: [String], index: Int,
                          isVideo: Bool,
                          finish: @escaping (URL?) -> Void) {
        guard index < candidates.count else {
            // Every file representation failed. Images get one
            // last data-based attempt; videos do not, loading
            // one into memory could be hundreds of MB.
            if isVideo { finish(nil) }
            else { loadImageData(provider, index: 0, finish: finish) }
            return
        }
        let typeId = candidates[index]
        provider.loadFileRepresentation(
            forTypeIdentifier: typeId) { [weak self] url, _ in
            guard let self else { finish(nil); return }
            if let url, let dest = Self.copyVerified(url, typeId: typeId) {
                finish(dest)
            } else {
                self.loadFile(provider, candidates: candidates,
                              index: index + 1, isVideo: isVideo,
                              finish: finish)
            }
        }
    }

    private func loadImageData(_ provider: NSItemProvider,
                               index: Int,
                               finish: @escaping (URL?) -> Void) {
        // Concrete types only, so the file extension always
        // matches the bytes actually written.
        let types: [UTType] = [.jpeg, .png]
        guard index < types.count else {
            loadImageObject(provider, finish: finish)
            return
        }
        let type = types[index]
        provider.loadDataRepresentation(
            forTypeIdentifier: type.identifier) { [weak self] data, _ in
            guard let self else { finish(nil); return }
            if let data, !data.isEmpty {
                let ext = type.preferredFilenameExtension ?? "jpg"
                let dest = DocumentPickerDelegate.uploadTempURL(
                    name: "IMG_" + UUID().uuidString + "." + ext)
                if (try? data.write(to: dest)) != nil,
                   Self.isUsableFile(dest) {
                    finish(dest)
                    return
                }
            }
            self.loadImageData(provider, index: index + 1,
                               finish: finish)
        }
    }

    private func loadImageObject(_ provider: NSItemProvider,
                                 finish: @escaping (URL?) -> Void) {
        guard provider.canLoadObject(ofClass: UIImage.self) else {
            finish(nil); return
        }
        provider.loadObject(ofClass: UIImage.self) { object, _ in
            guard let image = object as? UIImage,
                  let data = image.jpegData(compressionQuality: 0.95)
            else { finish(nil); return }
            let dest = DocumentPickerDelegate.uploadTempURL(
                name: "IMG_" + UUID().uuidString + ".jpg")
            if (try? data.write(to: dest)) != nil,
               Self.isUsableFile(dest) {
                finish(dest)
            } else {
                finish(nil)
            }
        }
    }

    /// Copy the representation's temp file (it is deleted when
    /// the load handler returns) and only report success when
    /// a non-empty file really landed at the destination.
    private static func copyVerified(_ url: URL,
                                     typeId: String) -> URL? {
        var name = url.lastPathComponent
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty { name = "IMG_" + UUID().uuidString }
        let ext = url.pathExtension.isEmpty
            ? (UTType(typeId)?.preferredFilenameExtension ?? "")
            : url.pathExtension.lowercased()
        if !ext.isEmpty {
            name = (name as NSString).deletingPathExtension
                + "." + ext
        }
        let dest = DocumentPickerDelegate.uploadTempURL(name: name)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        guard isUsableFile(dest) else {
            try? FileManager.default.removeItem(at: dest)
            return nil
        }
        return dest
    }

    private static func isUsableFile(_ url: URL) -> Bool {
        let attrs = try? FileManager.default
            .attributesOfItem(atPath: url.path)
        return ((attrs?[.size] as? NSNumber)?.int64Value ?? 0) > 0
    }
}

private var cameraPickerKey: UInt8 = 0

final class CameraPickerDelegate: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    private let completion: ([URL]?) -> Void
    init(_ completion: @escaping ([URL]?) -> Void) { self.completion = completion }

    func imagePickerController(_ picker: UIImagePickerController,
                               didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        guard let image = info[.originalImage] as? UIImage,
              let data = image.jpegData(compressionQuality: 0.9) else {
            completion(nil); return
        }
        let dest = DocumentPickerDelegate.uploadTempURL(
            name: "IMG_" + UUID().uuidString + ".jpg")
        do {
            try data.write(to: dest)
            completion([dest])
        } catch {
            completion(nil)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
        completion(nil)
    }
}

/// Floating attach menu: liquid-glass style card anchored
/// above the bottom-left corner, circular icon + label rows.
/// Tap outside to dismiss. iOS 18 has no UIGlassEffect (that
/// is iOS 26), so the glass is simulated: thick system
/// material (thin material let chat text bleed through and
/// washed the menu out, device 2026-12-20), a specular top
/// highlight, a bright hairline edge, a real drop shadow on
/// a wrapper (clipsToBounds on the card killed its own
/// shadow), and spring show/press motion.
final class AttachMenuView: UIView, UIGestureRecognizerDelegate {

    enum Choice { case camera, photos, files, quota, settings }
    var onSelect: ((Choice?) -> Void)?

    private let shadowWrap = UIView()
    // Ultra-thin material + a translucent tint overlay: thick
    // material read as plain opaque white with no visible
    // frost (device 2026-12-20, v1.1.23); ultra-thin lets
    // blurred shapes show through like real glass, and the
    // tint keeps row text readable over busy chat content.
    private let card = UIVisualEffectView(
        effect: UIBlurEffect(style: .systemUltraThinMaterial))
    private let tint = UIView()
    private let highlight = CAGradientLayer()

    init() {
        super.init(frame: .zero)
        // No dimming layer: a black scrim read as the whole
        // screen dropping brightness (device 2026-12-21).
        // Clear still receives the outside tap for dismissal.
        backgroundColor = .clear
        // Dismiss on background tap only. Without the delegate filter this
        // recognizer also receives taps on the card rows and (with the
        // default cancelsTouchesInView) swallows their touchUpInside,
        // so the rows look dead and no picker ever opens.
        let tap = UITapGestureRecognizer(target: self, action: #selector(backgroundTapped))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        addGestureRecognizer(tap)

        shadowWrap.translatesAutoresizingMaskIntoConstraints = false
        shadowWrap.layer.shadowColor = UIColor.black.cgColor
        shadowWrap.layer.shadowOpacity = 0.18
        shadowWrap.layer.shadowRadius = 28
        shadowWrap.layer.shadowOffset = CGSize(width: 0, height: 12)
        addSubview(shadowWrap)

        card.translatesAutoresizingMaskIntoConstraints = false
        card.layer.cornerRadius = 26
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.layer.borderWidth = 0.5
        shadowWrap.addSubview(card)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: shadowWrap.topAnchor),
            card.bottomAnchor.constraint(equalTo: shadowWrap.bottomAnchor),
            card.leadingAnchor.constraint(equalTo: shadowWrap.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: shadowWrap.trailingAnchor)
        ])
        tint.translatesAutoresizingMaskIntoConstraints = false
        tint.isUserInteractionEnabled = false
        tint.backgroundColor = UIColor { trait in
            trait.userInterfaceStyle == .dark
                ? UIColor.black.withAlphaComponent(0.20)
                : UIColor.white.withAlphaComponent(0.18)
        }
        card.contentView.addSubview(tint)
        NSLayoutConstraint.activate([
            tint.topAnchor.constraint(equalTo: card.contentView.topAnchor),
            tint.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor),
            tint.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor),
            tint.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor)
        ])
        // Specular sheen across the top of the glass.
        highlight.colors = [
            UIColor.white.withAlphaComponent(0.45).cgColor,
            UIColor.white.withAlphaComponent(0).cgColor
        ]
        highlight.startPoint = CGPoint(x: 0.5, y: 0)
        highlight.endPoint = CGPoint(x: 0.5, y: 0.45)
        card.contentView.layer.addSublayer(highlight)
        updateEdgeColor()

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -8)
        ])

        stack.addArrangedSubview(makeRow(icon: "camera", title: "摄像头", choice: .camera))
        stack.addArrangedSubview(makeRow(icon: "photo.on.rectangle", title: "照片", choice: .photos))
        stack.addArrangedSubview(makeRow(icon: "doc", title: "文件", choice: .files))
        stack.addArrangedSubview(makeRow(icon: "gauge.with.dots.needle.50percent", title: "额度", choice: .quota))
        stack.addArrangedSubview(makeRow(icon: "gearshape", title: "Muse lite设置", choice: .settings))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Clear background must still claim outside taps.
    override func point(inside point: CGPoint,
                        with event: UIEvent?) -> Bool {
        bounds.contains(point)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = card.bounds
        shadowWrap.layer.shadowPath = UIBezierPath(
            roundedRect: shadowWrap.bounds, cornerRadius: 26).cgPath
    }

    override func traitCollectionDidChange(
        _ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateEdgeColor()
    }

    /// Bright hairline edge, like light catching the rim of
    /// the glass; stronger in light mode, subtler in dark.
    private func updateEdgeColor() {
        let dark = traitCollection.userInterfaceStyle == .dark
        card.layer.borderColor = UIColor.white
            .withAlphaComponent(dark ? 0.22 : 0.65).cgColor
    }

    private func makeRow(icon: String, title: String, choice: Choice) -> UIControl {
        let row = UIControl()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 56).isActive = true
        row.layer.cornerRadius = 18
        row.layer.cornerCurve = .continuous

        let circle = UIView()
        circle.translatesAutoresizingMaskIntoConstraints = false
        circle.backgroundColor = .tertiarySystemFill
        circle.layer.cornerRadius = 20
        circle.layer.borderWidth = 0.5
        circle.layer.borderColor = UIColor.white
            .withAlphaComponent(0.35).cgColor
        circle.isUserInteractionEnabled = false
        row.addSubview(circle)

        let imageView = UIImageView(image: UIImage(systemName: icon))
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.tintColor = .label
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        circle.addSubview(imageView)

        let label = UILabel()
        label.text = title
        label.font = .systemFont(ofSize: 17)
        label.textColor = .label
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isUserInteractionEnabled = false
        row.addSubview(label)

        NSLayoutConstraint.activate([
            circle.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8),
            circle.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            circle.widthAnchor.constraint(equalToConstant: 40),
            circle.heightAnchor.constraint(equalToConstant: 40),
            imageView.centerXAnchor.constraint(equalTo: circle.centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: circle.centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 20),
            imageView.heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: circle.trailingAnchor, constant: 12),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: row.trailingAnchor, constant: -16)
        ])

        row.addAction(UIAction { [weak self] _ in self?.finish(choice) }, for: .touchUpInside)
        row.addAction(UIAction { _ in
            row.backgroundColor = .tertiarySystemFill
            UIView.animate(withDuration: 0.35, delay: 0,
                           usingSpringWithDamping: 0.7,
                           initialSpringVelocity: 0.5,
                           options: [.allowUserInteraction,
                                     .beginFromCurrentState]) {
                row.transform = CGAffineTransform(scaleX: 0.97, y: 0.97)
            }
        }, for: .touchDown)
        row.addAction(UIAction { _ in
            row.backgroundColor = .clear
            UIView.animate(withDuration: 0.45, delay: 0,
                           usingSpringWithDamping: 0.6,
                           initialSpringVelocity: 0.8,
                           options: [.allowUserInteraction,
                                     .beginFromCurrentState]) {
                row.transform = .identity
            }
        }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return row
    }

    func show(in parent: UIView) {
        frame = parent.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        parent.addSubview(self)
        NSLayoutConstraint.activate([
            shadowWrap.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 16),
            shadowWrap.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -96),
            shadowWrap.widthAnchor.constraint(equalToConstant: 248)
        ])
        alpha = 0
        shadowWrap.transform = CGAffineTransform(
            translationX: 0, y: 16).scaledBy(x: 0.92, y: 0.92)
        // allowUserInteraction + beginFromCurrentState: the
        // spring must be interruptible — tapping a row or
        // outside mid-animation responds immediately instead
        // of waiting for the animation to finish (device
        // 2026-12-20, v1.1.23).
        UIView.animate(withDuration: 0.5, delay: 0,
                       usingSpringWithDamping: 0.78,
                       initialSpringVelocity: 0.6,
                       options: [.allowUserInteraction,
                                 .beginFromCurrentState]) {
            self.alpha = 1
            self.shadowWrap.transform = .identity
        }
    }

    @objc private func backgroundTapped() { finish(nil) }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // Only taps landing directly on the dimmed background dismiss;
        // taps on the card (and its rows) must reach the row controls.
        touch.view === self
    }

    private func finish(_ choice: Choice?) {
        let callback = onSelect
        onSelect = nil
        UIView.animate(withDuration: 0.25, delay: 0,
                       options: [.curveEaseIn, .allowUserInteraction,
                                 .beginFromCurrentState], animations: {
            self.alpha = 0
            self.shadowWrap.transform = CGAffineTransform(
                translationX: 0, y: 10).scaledBy(x: 0.95, y: 0.95)
        }) { _ in
            self.removeFromSuperview()
            callback?(choice)
        }
    }
}

// MARK: - Native settings (external link mode)

/// How external links open. Persisted in UserDefaults, read on
/// each tap only -- no observers, no polling (heat fix).
enum ExternalLinkMode: String {
    case safari   // Safari app (default)
    case inApp    // SFSafariViewController sheet inside MuseLite

    private static let key = "muselite.externalLinkMode"

    static var current: ExternalLinkMode {
        get {
            ExternalLinkMode(
                rawValue: UserDefaults.standard.string(forKey: key) ?? ""
            ) ?? .safari
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Stuck-send auto recovery on/off (settings switch, user
/// 2026-12-21). Default on; read when the watchdog script
/// is injected and pushed live on toggle.
enum StuckRecovery {
    private static let key = "muselite.stuckRecovery"
    static var enabled: Bool {
        get {
            UserDefaults.standard.object(forKey: key) == nil
                || UserDefaults.standard.bool(forKey: key)
        }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

final class ExternalLinkSettingsViewController: UITableViewController {

    /// Called on toggle so the page flag updates immediately.
    var onStuckRecoveryToggle: ((Bool) -> Void)?

    private let modes: [(mode: ExternalLinkMode, title: String, detail: String)] = [
        (.safari, "Safari 应用", "跳出 MuseLite，在 Safari 打开（装了对应 App 时 iOS 可能跳该 App）"),
        (.inApp, "内置浏览器", "不离开 MuseLite，在 App 内弹窗口打开")
    ]

    init() {
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Approximate web-data size shown on the clear-cache row,
    /// measured off-thread when settings opens and after a
    /// clear. Nil until measured.
    private var webDataSizeText: String?
    private var clearingCache = false
    /// Per-directory sizes (largest first) shown under the
    /// clear-cache row. The row's web-data figure only sums
    /// Library/WebKit + Library/Caches, but iOS reported
    /// 868.9 MB total against 72.3 MB shown (device
    /// 2026-12-21) — the rest lives somewhere this list
    /// will name instead of guessing.
    private var storageBreakdown: [(name: String, size: String)] = []

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "Muse lite设置"
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self,
            action: #selector(doneTapped))
        tableView.register(UITableViewCell.self,
                           forCellReuseIdentifier: "mode")
        measureWebDataSize()
    }

    @objc private func doneTapped() {
        dismiss(animated: true)
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 3 }

    override func tableView(_ tableView: UITableView,
                            numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return modes.count
        case 1: return 1
        default: return 1 + storageBreakdown.count
        }
    }

    override func tableView(_ tableView: UITableView,
                            titleForHeaderInSection section: Int) -> String? {
        ["外链打开方式", "自动恢复", "存储"][section]
    }

    override func tableView(_ tableView: UITableView,
                            titleForFooterInSection section: Int) -> String? {
        switch section {
        case 0:
            return "点 GitHub 等外部链接时用哪种方式打开。空间内部跳转、登录和附件下载不受影响。"
        case 1:
            return "消息或视频卡在发送中约 30 秒时自动刷新页面恢复（草稿保留，附件需重新选）。关掉则完全不干预，卡住只能杀后台重进。"
        default:
            return "清理只删图片、视频等网页缓存，保留登录状态和本地数据；之后打开聊天时图片会重新加载。"
        }
    }

    override func tableView(_ tableView: UITableView,
                            cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: "mode", for: indexPath)
        var content = cell.defaultContentConfiguration()
        content.secondaryTextProperties.color = .secondaryLabel
        content.textProperties.font = .systemFont(ofSize: 17)
        content.secondaryTextProperties.font = .systemFont(ofSize: 13)
        content.imageProperties.reservedLayoutSize =
            CGSize(width: 30, height: 30)
        content.imageProperties.maximumSize =
            CGSize(width: 30, height: 30)
        content.imageProperties.cornerRadius = 8
        content.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: 12, leading: 16, bottom: 12, trailing: 16)
        func icon(_ name: String, _ color: UIColor) {
            content.image = UIImage(
                systemName: name,
                withConfiguration: UIImage.SymbolConfiguration(
                    pointSize: 15, weight: .semibold))
            content.imageProperties.tintColor = color
        }
        cell.accessoryView = nil
        cell.selectionStyle = .default
        if indexPath.section == 1 {
            content.text = "卡发送自动恢复"
            content.secondaryText = "卡约 30 秒自动刷新，不用杀后台"
            icon("arrow.clockwise", .systemGreen)
            let toggle = UISwitch()
            toggle.isOn = StuckRecovery.enabled
            toggle.addTarget(self,
                             action: #selector(stuckRecoveryToggled(_:)),
                             for: .valueChanged)
            cell.accessoryView = toggle
            cell.accessoryType = .none
            cell.selectionStyle = .none
        } else if indexPath.section == 2 {
            if indexPath.row == 0 {
                content.text = clearingCache ? "正在清理…" : "清理缓存"
                content.secondaryText = webDataSizeText.map {
                    "当前网页数据约 \($0)"
                } ?? "清除图片、视频等网页缓存，保留登录状态"
                icon("internaldrive", .systemOrange)
            } else {
                let item = storageBreakdown[indexPath.row - 1]
                content.text = item.name
                content.secondaryText = item.size
                icon("folder", .systemGray)
            }
            cell.accessoryType = .none
        } else {
            let item = modes[indexPath.row]
            content.text = item.title
            content.secondaryText = item.detail
            icon(item.mode == .safari ? "safari" : "rectangle.on.rectangle",
                 item.mode == .safari ? .systemBlue : .systemIndigo)
            cell.accessoryType = item.mode == ExternalLinkMode.current
                ? .checkmark : .none
            cell.tintColor = .systemBlue
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView,
                            didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 1 { return }
        if indexPath.section == 2 {
            if indexPath.row == 0 { confirmClearCache() }
            return
        }
        ExternalLinkMode.current = modes[indexPath.row].mode
        tableView.reloadData()
    }

    // MARK: Clear cache

    /// Cache-only website data types. Cookies, local storage
    /// and IndexedDB are deliberately kept so the login and
    /// page state survive; service worker registrations stay
    /// so the web app does not need to re-register.
    private static let cacheDataTypes: Set<String> = [
        WKWebsiteDataTypeDiskCache,
        WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeOfflineWebApplicationCache,
        WKWebsiteDataTypeFetchCache
    ]

    private func confirmClearCache() {
        guard !clearingCache else { return }
        let alert = UIAlertController(
            title: "清理缓存？",
            message: "删除图片、视频等网页缓存，保留登录状态。之后打开聊天时图片会重新加载。",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "清理", style: .default) {
            [weak self] _ in self?.clearCache()
        })
        present(alert, animated: true)
    }

    @objc private func stuckRecoveryToggled(_ toggle: UISwitch) {
        StuckRecovery.enabled = toggle.isOn
        onStuckRecoveryToggle?(toggle.isOn)
    }

    private func clearCache() {
        clearingCache = true
        tableView.reloadSections(IndexSet(integer: 2), with: .none)
        URLCache.shared.removeAllCachedResponses()
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: Self.cacheDataTypes) { records in
            store.removeData(ofTypes: Self.cacheDataTypes,
                             for: records) { [weak self] in
                // All of tmp, same as the launch cleanup:
                // it held 1.28 GB while web data was 75 MB.
                DispatchQueue.global(qos: .utility).async {
                    RootViewController.clearAllTempContents()
                    DispatchQueue.main.async {
                        self?.clearingCache = false
                        self?.measureWebDataSize()
                    }
                }
            }
        }
    }

    /// Sum of the WebKit/Caches directories in the app
    /// container, formatted for the row. Approximate (it
    /// includes kept local data), measured off-thread; this
    /// runs only when settings opens or after a clear.
    private func measureWebDataSize() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            var total: Int64 = 0
            if let library = fm.urls(for: .libraryDirectory,
                                     in: .userDomainMask).first {
                for name in ["WebKit", "Caches"] {
                    total += Self.directorySize(
                        library.appendingPathComponent(
                            name, isDirectory: true))
                }
            }
            let text = ByteCountFormatter.string(
                fromByteCount: total, countStyle: .file)
            // Whole-container breakdown: home subdirectories,
            // with Library split one level deeper (that is
            // where web data hides), largest first.
            var entries: [(name: String, bytes: Int64)] = []
            let home = URL(fileURLWithPath: NSHomeDirectory())
            let top = (try? fm.contentsOfDirectory(
                at: home, includingPropertiesForKeys: nil)) ?? []
            for url in top {
                if url.lastPathComponent == "Library" {
                    let subs = (try? fm.contentsOfDirectory(
                        at: url, includingPropertiesForKeys: nil)) ?? []
                    for sub in subs {
                        entries.append((
                            "Library/" + sub.lastPathComponent,
                            Self.directorySize(sub)))
                    }
                } else {
                    entries.append((url.lastPathComponent,
                                    Self.directorySize(url)))
                }
            }
            let breakdown = entries
                .filter { $0.bytes >= 1_000_000 }
                .sorted { $0.bytes > $1.bytes }
                .prefix(8)
                .map { (name: $0.name,
                        size: ByteCountFormatter.string(
                            fromByteCount: $0.bytes,
                            countStyle: .file)) }
            DispatchQueue.main.async {
                self?.webDataSizeText = text
                self?.storageBreakdown = Array(breakdown)
                self?.tableView.reloadSections(
                    IndexSet(integer: 2), with: .none)
            }
        }
    }

    private static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir)
        else { return 0 }
        // Allocated size, matching what iOS storage reports.
        func allocated(_ file: URL) -> Int64 {
            let values = try? file.resourceValues(forKeys: [
                .totalFileAllocatedSizeKey, .fileSizeKey])
            return Int64(values?.totalFileAllocatedSize
                         ?? values?.fileSize ?? 0)
        }
        if !isDir.boolValue { return allocated(url) }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [
                .totalFileAllocatedSizeKey, .fileSizeKey],
            options: []) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            total += allocated(file)
        }
        return total
    }
}
