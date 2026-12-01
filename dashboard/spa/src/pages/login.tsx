import { FormEvent, ReactNode, useEffect, useState } from "react"
import { useNavigate } from "@tanstack/react-router"
import { ArrowRight, Fingerprint, LoaderCircle } from "lucide-react"
import { api, setToken } from "../api"
import { toast } from "sonner"
import { ErrorFlash, useTheme } from "../components"
import { AuthShell } from "../components/auth-shell"
import { Button } from "@/components/ui/button"
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card"
import { Field, FieldFooter, FieldGroup, FieldLabel } from "@/components/ui/field"
import { Input } from "@/components/ui/input"
import { Separator } from "@/components/ui/separator"
import { b64urlToBuffer, bufferToB64url } from "../lib/base64url"
import { turnstileFailureText, useTurnstile } from "../hooks/use-turnstile"

// Baked at build time (Dockerfile ARG). Empty = no human verification.
const TURNSTILE_SITEKEY = (import.meta.env.VITE_TURNSTILE_SITEKEY as string | undefined)?.trim() || ""

type AuthStatus = {
  configured: boolean
  username?: string
  has_password: boolean
  has_totp: boolean
  has_passkey: boolean
}

export function Login() {
  const nav = useNavigate()
  const { theme } = useTheme()
  const [username, setUsername] = useState("")
  const [password, setPassword] = useState("")
  const [totpCode, setTotpCode] = useState("")
  const [challengeToken, setChallengeToken] = useState<string | null>(null)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [status, setStatus] = useState<AuthStatus | null>(null)
  // Both POSTs on the credentials step (password, passkey verify) must carry a
  // widget response when a sitekey is baked in; the TOTP step needs none.
  const turnstile = useTurnstile(TURNSTILE_SITEKEY, theme === "dark" ? "dark" : "light")
  // One predicate feeds the gates and the widget so they cannot drift into
  // "disabled with nothing to solve".
  const needsHumanCheck = TURNSTILE_SITEKEY !== ""
  const humanChecked = !needsHumanCheck || turnstile.token !== ""

  useEffect(() => {
    api<AuthStatus>("/auth/status").then(setStatus).catch(() => setStatus(null))
  }, [])

  useEffect(() => {
    if (status && !status.configured) nav({ to: "/setup" })
  }, [status, nav])

  async function submitPassword(e: FormEvent) {
    e.preventDefault()
    setBusy(true)
    setError(null)
    try {
      const body: Record<string, string> = { username, password }
      if (needsHumanCheck) {
        if (!turnstile.token) throw new Error("complete the human verification first")
        body.turnstile_token = turnstile.token
      }
      const res = await api<{ token: string }>("/auth/login", {
        method: "POST",
        body: body,
      })
      setToken(res.token)
      nav({ to: "/" })
    } catch (err: any) {
      if (err?.code === "totp_required") {
        setChallengeToken(err.extra?.challenge_token ?? null)
        setTotpCode("")
        setError(null)
      } else {
        setError(err.message || "sign in failed")
      }
      // the password POST spent the widget response either way (the TOTP step
      // needs none; going Back must find a fresh widget, not a dead token)
      if (needsHumanCheck) turnstile.reset()
    } finally {
      setBusy(false)
    }
  }

  async function submitTotp(e: FormEvent) {
    e.preventDefault()
    if (!challengeToken) return
    setBusy(true)
    setError(null)
    try {
      const res = await api<{ token: string; recovery_remaining?: number }>("/auth/login/totp", {
        method: "POST",
        body: { challenge_token: challengeToken, code: totpCode.trim() },
      })
      if (typeof res.recovery_remaining === "number") {
        toast.success(`Recovery key used — ${res.recovery_remaining} left`)
      }
      setToken(res.token)
      nav({ to: "/" })
    } catch (err: any) {
      setError(err.message || "verification failed")
    } finally {
      setBusy(false)
    }
  }

  async function passkeyLogin() {
    setBusy(true)
    setError(null)
    // only a verify POST spends the widget response: a cancelled OS prompt
    // or a failed assertion leaves the token perfectly good
    let posted = false
    try {
      if (needsHumanCheck && !turnstile.token) {
        throw new Error("complete the human verification first")
      }
      const opts = await api<{
        challenge: string
        rpId: string
        allowCredentials: { id: string }[]
        timeout: number
      }>("/auth/login/passkey/assertion/options", { method: "POST", body: {} })
      const cred = (await navigator.credentials.get({
        publicKey: {
          challenge: b64urlToBuffer(opts.challenge),
          rpId: opts.rpId,
          allowCredentials: opts.allowCredentials.map((c) => ({
            type: "public-key" as const,
            id: b64urlToBuffer(c.id),
          })),
          userVerification: "preferred" as UserVerificationRequirement,
          timeout: opts.timeout,
        },
      })) as PublicKeyCredential | null
      if (!cred) throw new Error("passkey cancelled")
      const response = cred.response as AuthenticatorAssertionResponse
      posted = true
      const res = await api<{ token: string }>("/auth/login/passkey/verify", {
        method: "POST",
        body: {
          id: cred.id,
          challenge: opts.challenge,
          turnstile_token: needsHumanCheck ? turnstile.token : undefined,
          response: {
            clientDataJSON: bufferToB64url(response.clientDataJSON),
            authenticatorData: bufferToB64url(response.authenticatorData),
            signature: bufferToB64url(response.signature),
          },
        },
      })
      setToken(res.token)
      nav({ to: "/" })
    } catch (err: any) {
      setError(err.message || "passkey sign in failed")
      if (posted && needsHumanCheck) turnstile.reset()
    } finally {
      setBusy(false)
    }
  }

  const hasPasskey = status?.has_passkey ?? false
  const heading = challengeToken ? "Two-factor verification" : "Sign in"
  const failureText = turnstileFailureText(turnstile.failure, turnstile.errorCode)
  // the widget's footnote: the cause with a Retry, else a line only once the
  // check is genuinely slow, else nothing
  let widgetNote: ReactNode = null
  if (turnstile.failure) {
    widgetNote = (
      <div role="alert" className="flex items-start justify-between gap-3 text-sm text-destructive">
        <span>{failureText}</span>
        <Button type="button" variant="ghost" size="sm" onClick={turnstile.reset}>
          Retry
        </Button>
      </div>
    )
  } else if (turnstile.waiting) {
    widgetNote = (
      <p role="status" className="text-xs text-muted-foreground">
        Verifying you are human…
      </p>
    )
  }

  return (
    <AuthShell title={heading} footer={<span>Operator accounts are managed in Account settings</span>}>
      <Card className="shadow-sm">
        <CardHeader className="text-center">
          <CardTitle className="text-xl">
            {heading}
          </CardTitle>
          <CardDescription>
            {challengeToken
              ? "Enter the 6-digit code — or paste a recovery key"
              : "Gateway console — operator access"}
          </CardDescription>
        </CardHeader>
        <CardContent>
          {error && <ErrorFlash message={error} />}

          {challengeToken ? (
            <form onSubmit={submitTotp}>
              <FieldGroup>
                <Field>
                  <FieldLabel htmlFor="totp-code">Authenticator code</FieldLabel>
                  <Input
                    id="totp-code"
                    autoComplete="one-time-code"
                    placeholder="123456"
                    value={totpCode}
                    onChange={(e) =>
                      setTotpCode(
                        e.target.value.toUpperCase().replace(/[^A-Z0-9-]/g, "").slice(0, 19),
                      )
                    }
                    autoFocus
                    required
                    className="text-center text-lg tracking-[0.25em] tabular-nums"
                  />
                </Field>
                <FieldFooter>
                  <Button type="button" variant="ghost" onClick={() => setChallengeToken(null)} disabled={busy}>
                    Back
                  </Button>
                  <Button type="submit" disabled={busy || totpCode.length < 6}>
                    {busy && <LoaderCircle className="animate-spin" />}
                    Verify
                  </Button>
                </FieldFooter>
              </FieldGroup>
            </form>
          ) : (
            <form onSubmit={submitPassword}>
              <FieldGroup>
                <Field>
                  <FieldLabel htmlFor="username">Username</FieldLabel>
                  <Input
                    id="username"
                    autoComplete="username"
                    spellCheck={false}
                    value={username}
                    onChange={(e) => setUsername(e.target.value)}
                    autoFocus
                    required
                  />
                </Field>
                <Field>
                  <FieldLabel htmlFor="password">Password</FieldLabel>
                  <Input
                    id="password"
                    type="password"
                    autoComplete="current-password"
                    value={password}
                    onChange={(e) => setPassword(e.target.value)}
                    required
                  />
                </Field>
                {needsHumanCheck && (
                  <Field>
                    {/* visible on purpose; the reserved height keeps the form
                        from jumping when the widget renders */}
                    <div key={turnstile.epoch} ref={turnstile.attach} className="min-h-[65px]" />
                    {widgetNote}
                  </Field>
                )}
                <Button type="submit" className="w-full" disabled={busy || !humanChecked}>
                  {busy && <LoaderCircle className="animate-spin" />}
                  Sign in
                  {!busy && <ArrowRight />}
                </Button>
              </FieldGroup>
            </form>
          )}

          {!challengeToken && hasPasskey && (
            <>
              <div className="after:border-border relative my-4 flex items-center">
                <Separator className="flex-1" />
                <span className="text-muted-foreground relative z-10 bg-card px-2 text-xs">or</span>
                <Separator className="flex-1" />
              </div>
              <Button
                type="button"
                variant="outline"
                className="w-full"
                onClick={passkeyLogin}
                disabled={busy || !humanChecked}
              >
                <Fingerprint />
                Use passkey
              </Button>
            </>
          )}
        </CardContent>
      </Card>
    </AuthShell>
  )
}
