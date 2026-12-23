// glkvm-firmware: additions to GL.iNet's web page, loaded by index.html beside
// their app (tools/apply-webui.sh adds the line). Three things:
//
//   1. Phone gestures on the video: tap to click, hold and drag, two fingers to
//      scroll, two-finger tap for a right click.
//   2. A free-space check before a disk image chosen with "Click" is uploaded.
//   3. An SSH switch under Settings > Security.
//
// It only uses the page's public surface: element ids, DOM events and kvmd's
// API. The app's own mouse code does the coordinates and the sending, so every
// video mode, the reversed-scrolling and primary-button settings and the
// relative mouse work the same as with a real mouse.
(() => {
  "use strict";

  const HOLD_MS = 400;
  const MOVE_PX = 8;
  const SCROLL_PX = 16;
  const LEFT = 0;
  const RIGHT = 2;

  // ----- Gestures -----

  const getBox = () => document.getElementById("stream-box");
  const getWrapper = () => document.getElementById("video-wrapper");

  // The app takes clicks on #video-wrapper while the mouse is absolute, and on
  // #stream-box under a pointer lock while it is relative. A phone has no
  // pointer lock, so one is reported for the length of a synthetic event, and
  // the app's attempt to take a real one after a click is skipped.
  let absolute = true;
  let modeAt = 0;
  let modeReady = Promise.resolve();

  const readMode = () => {
    if (Date.now() - modeAt < 3000) return;
    modeAt = Date.now();
    modeReady = fetch("/api/hid", {cache: "no-store"})
      .then((resp) => resp.json())
      .then((data) => {
        absolute = data.result.mouse.absolute !== false;
      })
      .catch(() => {});
  };

  const withLock = (box, func) => {
    Object.defineProperty(document, "pointerLockElement", {configurable: true, get: () => box});
    box.requestPointerLock = () => {};
    try {
      func();
    } finally {
      delete box.requestPointerLock;
      delete document.pointerLockElement;
    }
  };

  // The app sends nothing until the mouse is over the video or locked to it.
  const enableMouse = (box) => {
    if (absolute) box.dispatchEvent(new MouseEvent("mouseenter"));
    else document.dispatchEvent(new Event("pointerlockchange"));
  };

  const fire = (type, pos, opts = {}) => {
    const box = getBox();
    const target = type === "mousemove" || absolute ? getWrapper() : box;
    if (!box || !target) return;
    const Kind = type === "wheel" ? WheelEvent : MouseEvent;
    const event = new Kind(type, {bubbles: true, cancelable: true, clientX: pos.x, clientY: pos.y, ...opts});
    withLock(box, () => {
      enableMouse(box);
      target.dispatchEvent(event);
    });
  };

  // The app sends a move from a timer or at "touchend", and a button at once.
  // Without the touchend a click would land where the pointer was before.
  const moveTo = (pos, last = pos) => {
    fire("mousemove", pos, {movementX: Math.round(pos.x - last.x), movementY: Math.round(pos.y - last.y)});
    const box = getBox();
    if (box) box.dispatchEvent(new Event("touchend"));
  };

  const button = (which, down, pos) => fire(down ? "mousedown" : "mouseup", pos, {button: which});

  const click = async (which, pos) => {
    await modeReady;
    button(which, true, pos);
    button(which, false, pos);
  };

  // state: "" (nothing), "tap", "move", "drag", "two" (two fingers, still a tap), "scroll", "done"
  let state = "";
  let start = null;
  let last = null;
  let scrolled = null;
  let timer = 0;

  const middle = (touches) => ({
    x: (touches[0].clientX + touches[1].clientX) / 2,
    y: (touches[0].clientY + touches[1].clientY) / 2,
  });
  const point = (touch) => ({x: touch.clientX, y: touch.clientY});
  const far = (a, b) => Math.hypot(a.x - b.x, a.y - b.y) > MOVE_PX;

  // With the video shown in its real size, one finger moves the view instead.
  const getScroller = () => {
    for (let elem = getBox(); elem && elem !== document.body; elem = elem.parentElement) {
      const {overflowX, overflowY} = getComputedStyle(elem);
      if (/auto|scroll/.test(overflowX) && elem.scrollWidth > elem.clientWidth + 1) return elem;
      if (/auto|scroll/.test(overflowY) && elem.scrollHeight > elem.clientHeight + 1) return elem;
    }
    return null;
  };

  const endDrag = () => {
    if (state === "drag") button(LEFT, false, last);
  };

  const onStart = (event) => {
    clearTimeout(timer);
    readMode();
    const count = event.targetTouches.length;
    if (count === 1) {
      state = "tap";
      start = last = point(event.targetTouches[0]);
      getBox().focus({preventScroll: true});
      if (absolute) moveTo(start);
      timer = setTimeout(async () => {
        await modeReady;
        if (state !== "tap") return;
        state = "drag";
        button(LEFT, true, last);
        if (navigator.vibrate) navigator.vibrate(20);
      }, HOLD_MS);
    } else {
      endDrag();
      if (state === "") start = last = point(event.targetTouches[0]); // Both fingers at once.
      state = count === 2 && ["", "tap", "move"].includes(state) ? "two" : "done";
      if (state === "two") {
        if (absolute) moveTo(start);
        scrolled = middle(event.targetTouches);
      }
    }
  };

  const onMove = (event) => {
    if (state === "tap" || state === "move" || state === "drag") {
      const pos = point(event.targetTouches[0]);
      if (state === "tap") {
        if (!far(pos, start)) return;
        clearTimeout(timer);
        state = "move";
      }
      const scroller = state === "move" ? getScroller() : null;
      if (scroller) scroller.scrollBy({left: last.x - pos.x, top: last.y - pos.y, behavior: "instant"});
      else moveTo(pos, last);
      last = pos;
    } else if ((state === "two" || state === "scroll") && event.targetTouches.length === 2) {
      const pos = middle(event.targetTouches);
      if (state === "two" && !far(pos, scrolled)) return;
      state = "scroll";
      // The page follows the fingers. 100 is one wheel step to the app.
      for (const [axis, delta] of [["x", "deltaX"], ["y", "deltaY"]]) {
        const steps = Math.trunc((scrolled[axis] - pos[axis]) / SCROLL_PX);
        for (let i = 0; i < Math.abs(steps); i++) fire("wheel", pos, {[delta]: 100 * Math.sign(steps)});
        scrolled[axis] -= steps * SCROLL_PX;
      }
    }
  };

  const onEnd = (event) => {
    if (event.targetTouches.length) return;
    clearTimeout(timer);
    if (event.type === "touchend") {
      if (state === "tap") click(LEFT, start);
      else if (state === "two") click(RIGHT, start);
    }
    endDrag();
    state = "";
  };

  const handlers = {touchstart: onStart, touchmove: onMove, touchend: onEnd, touchcancel: onEnd};
  for (const [type, handler] of Object.entries(handlers)) {
    // Runs before the app's own touch handlers, which only know one-finger moves.
    window.addEventListener(type, (event) => {
      if (!event.isTrusted || !event.target || event.target.id !== "video-wrapper") return;
      if (event.cancelable) event.preventDefault();
      event.stopImmediatePropagation();
      handler(event);
    }, {capture: true, passive: false});
  }

  readMode();

  // ----- Free space -----

  // The app checks the size of a dropped file, not of one picked in the file
  // dialog: it starts sending that, and the KVM refuses it with no clear reason.

  const gigabytes = (bytes) => `${(bytes / 2 ** 30).toFixed(1)} GB`;

  const notify = (text) => {
    const box = document.createElement("div");
    box.setAttribute("role", "alert");
    box.textContent = text;
    box.style.cssText = "position:fixed; top:16px; left:50%; transform:translateX(-50%); z-index:10000;"
      + "max-width:min(560px,90vw); padding:10px 16px; border-radius:8px; font-size:14px;"
      + "color:#fff; background:#c23934; box-shadow:0 6px 16px rgba(0,0,0,.3)";
    document.body.append(box);
    setTimeout(() => box.remove(), 8000);
  };

  window.addEventListener("change", async (event) => {
    const input = event.target;
    if (!event.isTrusted || input.id !== "upload-msd-file" || !input.files.length) return;
    event.stopImmediatePropagation();
    const [file] = input.files;
    const free = await fetch("/api/msd", {cache: "no-store"})
      .then((resp) => resp.json())
      .then((data) => data.result.storage.parts[""].free)
      .catch(() => Infinity); // The KVM still refuses what does not fit.
    if (file.size > free) {
      input.value = "";
      notify(`${file.name} is ${gigabytes(file.size)}, and the KVM has ${gigabytes(free)} free. It was not uploaded.`);
    } else {
      input.dispatchEvent(new Event("change", {bubbles: true}));
    }
  }, true);

  // ----- SSH switch -----

  const SECTION_ID = "glkvm-extras-ssh";
  let known = null; // The last status from the KVM, or null when it has no such API.

  const sshApi = async (enabled) => {
    const resp = await fetch(enabled === undefined ? "/api/system/ssh_status" : "/api/system/ssh_enabled", {
      cache: "no-store",
      ...(enabled === undefined ? {} : {
        method: "POST",
        headers: {"Content-Type": "application/json"},
        body: JSON.stringify({enabled}),
      }),
    });
    const data = await resp.json();
    if (!data.ok) throw new Error(data.result && data.result.error_msg);
    return data.result;
  };

  const buildSection = (model) => {
    // Copies the "Access Password" section's shell, so the theme's styles apply.
    const section = model.cloneNode(true);
    section.id = SECTION_ID;
    const rows = [...section.querySelectorAll(".flex-btw")];
    const row = rows.find((elem) => elem.querySelector("[role=switch]"));
    rows.filter((elem) => elem !== row).forEach((elem) => elem.remove());
    section.firstElementChild.textContent = "SSH";
    const [title, note] = row.firstElementChild.children;
    const toggle = row.querySelector("[role=switch]");
    title.textContent = "SSH access";

    const show = (text) => {
      toggle.setAttribute("aria-checked", String(known.enabled));
      toggle.setAttribute("aria-label", "SSH access");
      toggle.classList.toggle("ant-switch-checked", known.enabled);
      note.textContent = text || "Let computers on the network sign in over SSH. Turning it off ends open sessions.";
    };
    toggle.addEventListener("click", async () => {
      toggle.disabled = true;
      let error = "";
      try {
        known = await sshApi(!known.enabled);
      } catch (ex) {
        error = `Not changed: ${ex.message || "the KVM did not answer"}`;
        known = await sshApi().catch(() => known);
      }
      toggle.disabled = false;
      show(error);
    });
    show();
    return section;
  };

  let busy = false;
  const addSection = async () => {
    if (busy || document.getElementById(SECTION_ID)) return;
    const icon = document.querySelector('.settings-modal .menu.active use[*|href="#gl-kvm-Security"]');
    if (!icon) return;
    busy = true;
    try {
      known = await sshApi().catch(() => null);
      const toggle = document.querySelector(".settings-modal .content .mb-5 [role=switch]");
      const model = toggle && toggle.closest(".mb-5");
      if (known && model && icon.isConnected && !document.getElementById(SECTION_ID)) {
        model.after(buildSection(model));
      }
    } finally {
      // Without the API, look again only after the page changes and a pause.
      setTimeout(() => { busy = false; }, known ? 0 : 5000);
    }
  };

  new MutationObserver(addSection).observe(document.documentElement, {childList: true, subtree: true});
})();
