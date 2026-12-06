/*-----------------------------------------------------------
  File ......: hix_test_audit_c2.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C2 — published
               hardcoded fallback keys in hix_jwt/csrf/token/
               resource. If HIX_KeyGet is reached with the slot
               empty (no HIX_KeySet, no HIX_KeysLoadFromAppConfig),
               current code returns "H!x@JWT@2026", "H!x@CSRF@2026",
               "H!x@TOKEN@2026" and "H!x@RES@2026" — all published
               in the source tree. Any deployment that never wires
               HIX_Keys up signs tokens with an attacker-known secret.
               Fix: engines must call HIX_KeyGet(slot, "") so the
               fallback is just the empty string, surfacing the
               misconfiguration instead of silently signing with
               a public secret. HIX_MwJwtConfig must expose only
               a key_set boolean, never the raw value.
  Usage      : ./app.exe --cli Audit/C02
 -----------------------------------------------------------*/

FUNCTION HIX_TestAuditC2_Run()

   LOCAL hCtx       := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL hSavedKeys, cJwt, cToken, hJwtCfg
   LOCAL cBadPattern := "H!x@"

   // Snapshot current store, then wipe. Engines MUST work off an empty
   // store without silently falling back to published defaults.
   hSavedKeys := _SnapshotKeysC2()
   HIX_KeysReset()

   cJwt   := HIX_JwtDefaultKey()
   cToken := HIX_TokenGetSecret()

   HixTU_Check( hCtx, ! ( cBadPattern $ cJwt ), ;
      "C02: HIX_JwtDefaultKey no cae al fallback H!x@...", ;
      "sin patron H!x@", iif( Empty( cJwt ), "<vacio>", cJwt ) )

   HixTU_Check( hCtx, ! ( cBadPattern $ cToken ), ;
      "C02: HIX_TokenGetSecret no cae al fallback H!x@...", ;
      "sin patron H!x@", iif( Empty( cToken ), "<vacio>", cToken ) )

   // HIX_MwJwtConfig must not surface the actual key — only a boolean.
   // Returning the raw value turns the diagnostic endpoint into a
   // key-exfil primitive.
   HIX_KeySet( "jwt", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" )
   hJwtCfg := HIX_MwJwtConfig()

   HixTU_Check( hCtx, ! hb_HHasKey( hJwtCfg, "key" ), ;
      "C02: HIX_MwJwtConfig no expone la clave en claro", ;
      "key ausente del hash", ;
      iif( hb_HHasKey( hJwtCfg, "key" ), "key=" + hb_CStr( hJwtCfg[ "key" ] ), "<ausente>" ) )

   HixTU_Check( hCtx, hb_HHasKey( hJwtCfg, "key_set" ) .AND. hJwtCfg[ "key_set" ] == .T., ;
      "C02: HIX_MwJwtConfig expone key_set booleano", ;
      "key_set=.T.", ;
      iif( hb_HHasKey( hJwtCfg, "key_set" ), hb_CStr( hJwtCfg[ "key_set" ] ), "<ausente>" ) )

   _RestoreKeysC2( hSavedKeys )

RETURN hCtx

STATIC FUNCTION _SnapshotKeysC2()
   LOCAL hOut := { => }
   LOCAL aSlots := { "csrf", "jwt", "session", "token", "resource" }
   LOCAL cSlot
   FOR EACH cSlot IN aSlots
      IF HIX_KeyExists( cSlot )
         hOut[ cSlot ] := HIX_KeyGet( cSlot, "" )
      ENDIF
   NEXT
RETURN hOut

STATIC PROCEDURE _RestoreKeysC2( hKeys )
   LOCAL cSlot
   HIX_KeysReset()
   FOR EACH cSlot IN hb_HKeys( hKeys )
      HIX_KeySet( cSlot, hKeys[ cSlot ] )
   NEXT
RETURN
