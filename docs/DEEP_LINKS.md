# Internet access and deep links

## Internet permission (was missing)
| Platform | Change |
|---|---|
| Android | `INTERNET` + `ACCESS_NETWORK_STATE` added to `android/app/src/main/AndroidManifest.xml`. Previously only debug/profile builds had it, so **release builds had no network**. |
| macOS | `com.apple.security.network.client` added to both entitlement files (sandboxed apps cannot make outgoing connections without it). |
| iOS / web / Windows / Linux | Outgoing HTTPS needs no extra permission. |

## Deep links
Custom scheme `lavenga://` and verified web links `https://lavenga.app/...`:

| Link | Opens |
|---|---|
| `lavenga://booking/<id>` | booking detail (customer `/c`, manager `/m`, admin `/a`) |
| `lavenga://pay/<booking>/processing?p=<payment>` | payment result (`success`, `failure` also accepted). Used by the `payments-ipn` return redirect |
| `lavenga://refund/<id>`, `lavenga://support/<id>` | refund / complaint-chat detail |
| `lavenga://space/<id>`, `studio/<id>`, `offers`, `notifications` | discovery screens |
| `lavenga://auth-callback` | Supabase email confirmation / password reset; handled by `supabase_flutter` |

How it works: `lib/core/router/deep_links.dart` (`resolveDeepLink`, unit-tested) translates links; `app_router.dart` applies it in the redirect and in `onException`. A link opened while signed out is remembered and opened right after sign-in. IDs are whitelisted (`[A-Za-z0-9_-]`), unknown links go to `/splash`, other web hosts are ignored.

Wired in: Android intent filters (`lavenga` scheme and `https://lavenga.app`, autoVerify), iOS `CFBundleURLTypes` + `FlutterDeepLinkingEnabled`.

## Things you must still do outside the code
1. **Supabase > Authentication > URL Configuration > Redirect URLs**: add `lavenga://auth-callback`. The app already passes it as `emailRedirectTo` / `redirectTo`.
2. **Email templates** (Authentication > Email Templates): use `{{ .ConfirmationURL }}` for the confirm/reset button, or `{{ .Token }}` to show the 6-digit code. For booking emails link to `https://lavenga.app/booking/{{ booking_id }}`.
3. **Android verified links**: host `https://lavenga.app/.well-known/assetlinks.json`:
```json
[{"relation":["delegate_permission/common.handle_all_urls"],
  "target":{"namespace":"android_app","package_name":"com.example.lavenga",
            "sha256_cert_fingerprints":["<YOUR_RELEASE_KEY_SHA256>"]}}]
```
4. **iOS universal links**: add the *Associated Domains* capability `applinks:lavenga.app` in Xcode and host `/.well-known/apple-app-site-association` (`{"applinks":{"details":[{"appIDs":["<TEAMID>.com.example.lavenga"],"components":[{"/":"/booking/*"},{"/":"/support/*"},{"/":"/refund/*"},{"/":"/pay/*"}]}]}}`). Custom-scheme links already work without this.
5. The package id `com.example.lavenga` is still the Flutter default; change it before release.

## Push notifications (not built)
The in-app notification list already deep-links on tap. For push, add Firebase Cloud Messaging; send the same link in the payload (`{"link":"lavenga://booking/<id>"}`), and on tap pass it to `GoRouter.go(resolveDeepLink(...))`. The Android 13 `POST_NOTIFICATIONS` permission is already declared; iOS needs the Push capability and an APNs key.
