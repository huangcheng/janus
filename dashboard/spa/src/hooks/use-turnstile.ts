import { useCallback, useEffect, useRef, useState } from "react"

/**
 * Cloudflare Turnstile for the sign-in form — ported from the Custos console
 * (2026-12-01) and hardened on review. What the bare widget never tells an
 * operator, this hook does:
 *
 * - why it is not producing a token (script blocked, Cloudflare error, or a
 *   stalled challenge), each with a Retry that remounts the widget;
 * - a stall watchdog armed BEFORE the script is requested, because a
 *   blackholed connection fires neither onload nor onerror (suspended while a
 *   human is mid-checkbox), and a bounded loader so a hung request can be
 *   retried instead of pending forever;
 * - a token read through a ref, since a `setToken(updater)` side effect never
 *   runs when the value is unchanged;
 * - real teardown: the widget is removed through the API on detach/remount,
 *   not just dropped with its container.
 *
 * The widget is visible on purpose (appearance "always") and English: the
 * console is English, and a silent widget reads as "verification is off".
 * Responses are single-use: `reset()` bumps `epoch`, which remounts the
 * container and renders a fresh widget.
 */

/** How long a widget may run without issuing a token before the form says so.
 *  Cloudflare's check is normally ~1–5 s; 20 s covers a slow VPN path. */
export const TURNSTILE_STALL_MS = 20_000
/** The "verifying" line waits so a normal ~1–5 s check never flashes it. */
const WAITING_AFTER_MS = 1_500

export type TurnstileFailure = null | "load" | "verify" | "stall"

type RenderOptions = {
  sitekey: string
  action?: string
  theme?: "light" | "dark" | "auto"
  size?: "normal" | "compact" | "flexible"
  appearance?: "always" | "execute" | "interaction-only"
  language?: string
  callback?: (token: string) => void
  "expired-callback"?: () => void
  "error-callback"?: (code?: unknown) => void
  "before-interactive-callback"?: () => void
  "after-interactive-callback"?: () => void
}

type TurnstileApi = {
  render: (el: HTMLElement, opts: RenderOptions) => string
  reset: (widgetId?: string) => void
  remove: (widgetId?: string) => void
}

declare global {
  interface Window {
    turnstile?: TurnstileApi
  }
}

export function turnstileFailureText(failure: TurnstileFailure, errorCode: string): string {
  switch (failure) {
    case "load":
      return "Could not load the human-verification widget (challenges.cloudflare.com). Check your network or content blocker, then retry."
    case "stall":
      return `Still verifying after ${TURNSTILE_STALL_MS / 1000} seconds — Cloudflare's check can be slow or stall on VPN/datacenter networks. Retry, or switch network.`
    case "verify":
      return `Human verification failed${errorCode ? ` (${errorCode})` : ""}. Retry.`
    default:
      return ""
  }
}

// At most one api.js request is in flight at a time: a retry must not stack
// scripts whose late onload would render into detached nodes. A request that
// neither loads nor errors is released after the stall window so Retry can
// ask again instead of waiting on a promise that never settles (the abandoned
// script may still land; api.js is idempotent, so a second copy is harmless).
let loader: Promise<void> | null = null
// bumped per request so an abandoned attempt can only release itself
let loaderSeq = 0
function loadTurnstile(): Promise<void> {
  if (window.turnstile) return Promise.resolve()
  if (!loader) {
    const seq = ++loaderSeq
    loader = new Promise((resolve, reject) => {
      const script = document.createElement("script")
      script.src = "https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit"
      script.async = true
      let timer: number | null = null
      const release = () => {
        if (timer !== null) window.clearTimeout(timer)
        if (loaderSeq === seq) loader = null
      }
      script.onerror = () => {
        release()
        reject(new Error("turnstile script failed to load"))
      }
      script.onload = () => {
        if (window.turnstile) {
          release()
          resolve()
        } else {
          // a proxy answering 200 with HTML, a captive portal, an extension
          // that strips the script: loaded, but no API
          release()
          reject(new Error("turnstile script loaded without the API"))
        }
      }
      timer = window.setTimeout(() => {
        if (!window.turnstile) {
          release()
          reject(new Error("turnstile script did not load in time"))
        }
      }, TURNSTILE_STALL_MS)
      document.head.append(script)
    })
  }
  return loader
}

export function useTurnstile(sitekey: string, theme: "light" | "dark") {
  const [token, setToken] = useState("")
  const [failure, setFailure] = useState<TurnstileFailure>(null)
  const [errorCode, setErrorCode] = useState("")
  // shown only once the check is genuinely slow (never flashes on a normal run)
  const [waiting, setWaiting] = useState(false)
  const stallTimer = useRef<number | null>(null)
  const waitTimer = useRef<number | null>(null)
  const widgetId = useRef<string | null>(null)
  // read by the watchdog without subscribing to token state
  const tokenRef = useRef("")
  const mounted = useRef(true)
  const clearTimers = useCallback(() => {
    if (stallTimer.current !== null) {
      window.clearTimeout(stallTimer.current)
      stallTimer.current = null
    }
    if (waitTimer.current !== null) {
      window.clearTimeout(waitTimer.current)
      waitTimer.current = null
    }
  }, [])
  // every terminal state clears the "still verifying" line with its timers
  const settle = useCallback(() => {
    clearTimers()
    if (mounted.current) setWaiting(false)
  }, [clearTimers])
  const teardownWidget = useCallback(() => {
    if (widgetId.current !== null) {
      window.turnstile?.remove(widgetId.current)
      widgetId.current = null
    }
  }, [])
  useEffect(() => {
    mounted.current = true
    return () => {
      // the script's onload / the widget's callbacks can still fire after the
      // screen unmounts (login succeeded mid-challenge): nothing may arm a
      // timer afterwards. The widget itself is torn down by the ref detach
      // (attach(null)), which React calls on a real unmount — not here, where
      // StrictMode replays the effect without re-attaching the ref.
      mounted.current = false
      clearTimers()
    }
  }, [clearTimers])
  const armStall = useCallback(() => {
    if (!mounted.current) return
    clearTimers()
    waitTimer.current = window.setTimeout(() => {
      waitTimer.current = null
      if (mounted.current && !tokenRef.current) setWaiting(true)
    }, WAITING_AFTER_MS)
    stallTimer.current = window.setTimeout(() => {
      stallTimer.current = null
      if (mounted.current && !tokenRef.current) {
        // a stall is terminal: the "still verifying" line must not outlive it
        if (waitTimer.current !== null) {
          window.clearTimeout(waitTimer.current)
          waitTimer.current = null
        }
        setWaiting(false)
        setFailure("stall")
      }
    }, TURNSTILE_STALL_MS)
  }, [clearTimers])
  const attach = useCallback(
    (node: HTMLDivElement | null) => {
      // React detaches the ref on unmount and on every epoch remount: the old
      // widget must go through the API, or its iframe state leaks
      if (!node) {
        clearTimers()
        teardownWidget()
        return
      }
      if (!sitekey) return
      const render = () => {
        // a late script load after the container was remounted: nothing to do
        if (!mounted.current || !node.isConnected || !window.turnstile) return
        try {
          teardownWidget()
          node.replaceChildren()
          setFailure(null)
          setErrorCode("")
          widgetId.current = window.turnstile.render(node, {
            sitekey,
            action: "login",
            callback: (t: string) => {
              settle()
              tokenRef.current = t
              setFailure(null)
              setErrorCode("")
              setToken(t)
            },
            // a response lives ~5 minutes and this form can outlive it:
            // never keep a dead token the server would reject — a rejected
            // submit costs a lockout row on valid credentials. The
            // re-verification can stall like the first run, so re-arm.
            "expired-callback": () => {
              tokenRef.current = ""
              setToken("")
              armStall()
            },
            "error-callback": (code?: unknown) => {
              settle()
              tokenRef.current = ""
              setToken("")
              setFailure("verify")
              setErrorCode(code === undefined ? "" : String(code))
            },
            // a checkbox waiting for a human is not a stall: suspend the
            // watchdog while the operator can act, re-arm once they have
            "before-interactive-callback": clearTimers,
            "after-interactive-callback": armStall,
            size: "flexible",
            appearance: "always",
            theme,
            language: "en",
          })
          armStall()
        } catch (err) {
          // a throwing render (bad sitekey, zero-size container) must not
          // escape the ref callback and leave the form silently dead
          console.error("turnstile render failed", err)
          clearTimers()
          setFailure("verify")
          setErrorCode("widget could not start")
        }
      }
      if (window.turnstile) {
        render()
        return
      }
      // a hanging load fires neither onload nor onerror: arm the watchdog
      // before the script is requested so the form still explains itself
      armStall()
      loadTurnstile()
        .then(() => render())
        .catch(() => {
          if (!mounted.current) return
          settle()
          setFailure("load")
        })
    },
    [sitekey, theme, armStall, settle, teardownWidget],
  )
  // A widget response is single-use. Bumping `epoch` remounts the container,
  // which re-invokes the ref callback and renders a fresh widget.
  const [epoch, setEpoch] = useState(0)
  const reset = useCallback(() => {
    settle()
    tokenRef.current = ""
    setToken("")
    setFailure(null)
    setErrorCode("")
    setEpoch((prev) => prev + 1)
  }, [settle])
  return { token, attach, reset, epoch, failure, errorCode, waiting }
}
