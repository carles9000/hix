/*-----------------------------------------------------------
  File ......: hix_test_audit_c1.prg
  Author.....: Charly 9000
  Created....: 2026-11-25
  Description: Regression test for audit finding C1 — cookie SID
               path traversal. _HixSidStrip only removes Apache
               route suffix, does not validate hex-only format.
               A malicious cookie like
                   HIXSID=aaa/../../victim.txt.
               reaches _HixSessionFilePath via file storage mode,
               trips HMAC check inside _HixSessionFileLoad and
               calls HIX_SafeErase() on the attacker-controlled
               path. Any file inside HIX_SafeRegisterDir() roots
               can be wiped.
  Usage      : ./app.exe --cli Audit/C01
 -----------------------------------------------------------*/
#include "hbclass.ch"

CLASS TMockIOC1
   DATA cWritten INIT ""
   METHOD Write( cData ) INLINE ( ::cWritten += iif( ValType(cData)=="C", cData, "" ), .T. )
ENDCLASS

CLASS TMockRequestC1
   DATA cPath           INIT "/"
   DATA cMethod         INIT "GET"
   DATA cIP             INIT "127.0.0.1"
   DATA hHeaders        INIT { => }
   DATA hExtraHeaders   INIT { => }
   DATA hData           INIT { => }
   DATA hCookies        INIT NIL
   DATA lKeepAlive      INIT .F.
   DATA lResponded      INIT .F.
   DATA lStreaming      INIT .F.
   DATA cEchoBuffer     INIT ""
   DATA cResponseMime   INIT "html"
   DATA nResponseStatus INIT 200
   DATA nStatus         INIT 0
   DATA cBody           INIT ""
   DATA oIO
   METHOD New()
   METHOD Respond( xData, cMime, nStatus, hExtra )
   METHOD Header( cKey, xDef )
   METHOD Cookie( cName, xDef )
   METHOD IsHttps() INLINE .F.
ENDCLASS

METHOD New() CLASS TMockRequestC1
   ::oIO           := TMockIOC1():New()
   ::hHeaders      := { => }
   ::hExtraHeaders := { => }
   ::hData         := { => }
   ::hCookies      := NIL
RETURN Self

METHOD Header( cKey, xDef ) CLASS TMockRequestC1
   hb_default( @xDef, "" )
RETURN hb_HGetDef( ::hHeaders, Lower( cKey ), xDef )

METHOD Cookie( cName, xDef ) CLASS TMockRequestC1
   LOCAL cRaw, aPairs, cPair, nEq
   hb_default( @xDef, "" )
   IF ::hCookies == NIL
      ::hCookies := { => }
      cRaw := ::Header( "cookie", "" )
      IF ! Empty( cRaw )
         aPairs := hb_ATokens( cRaw, ";" )
         FOR EACH cPair IN aPairs
            cPair := AllTrim( cPair )
            nEq   := At( "=", cPair )
            IF nEq > 0
               ::hCookies[ AllTrim( Left( cPair, nEq - 1 ) ) ] := AllTrim( SubStr( cPair, nEq + 1 ) )
            ENDIF
         NEXT
      ENDIF
   ENDIF
RETURN hb_HGetDef( ::hCookies, cName, xDef )

METHOD Respond( xData, cMime, nStatus, hExtra ) CLASS TMockRequestC1
   HB_SYMBOL_UNUSED( cMime )
   HB_SYMBOL_UNUSED( hExtra )
   hb_default( @nStatus, 200 )
   ::lResponded := .T.
   ::nStatus    := nStatus
   ::cBody      := iif( ValType( xData ) == "C", xData, "" )
RETURN Self

STATIC FUNCTION _CtxC1( cSid )
   LOCAL oReq := TMockRequestC1():New()
   IF ! Empty( cSid )
      oReq:hHeaders[ "cookie" ] := "HIXSID=" + cSid
   ENDIF
RETURN THixContext():New( oReq )

STATIC PROCEDURE _WipeDir( cDir )
   LOCAL aFiles, aEntry, cFull
   IF ! hb_DirExists( cDir ) ; RETURN ; ENDIF
   aFiles := Directory( cDir + hb_ps() + "*.*", "D" )
   FOR EACH aEntry IN aFiles
      IF aEntry[ 1 ] == "." .OR. aEntry[ 1 ] == ".."
         LOOP
      ENDIF
      cFull := cDir + hb_ps() + aEntry[ 1 ]
      IF "D" $ aEntry[ 5 ]
         _WipeDir( cFull )
      ELSE
         HIX_SafeErase( cFull )
      ENDIF
   NEXT
   HIX_SafeDirDelete( cDir )
RETURN

FUNCTION HIX_TestAuditC1_Run()

   LOCAL hCtx     := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }
   LOCAL cTempRoot, cSessDir, cPivotDir, cVictim, cFakeEntry
   LOCAL oCtx, cFinalSid, cAttackSid
   LOCAL lVictimKept

   // Layout:
   //   <hb_DirTemp()>/hix_tm_audit_c1/            (root, registered via app.prg INIT)
   //   <...>/hix_tm_audit_c1/victim.txt           <-- decoy to protect
   //   <...>/hix_tm_audit_c1/sess/                <-- session storage
   //   <...>/hix_tm_audit_c1/sess/sess_pivot/     <-- real sub-dir, makes traversal
   //                                                 reachable regardless of
   //                                                 lexical-vs-physical resolve
   cTempRoot := hb_DirTemp() + "hix_tm_audit_c1"
   cSessDir  := cTempRoot + hb_ps() + "sess"
   cPivotDir := cSessDir  + hb_ps() + "sess_pivot"
   cVictim   := cTempRoot + hb_ps() + "victim.txt"

   // Clean slate
   _WipeDir( cTempRoot )

   hb_DirCreate( cTempRoot )
   hb_DirCreate( cSessDir  )
   hb_DirCreate( cPivotDir )

   // Decoy content: valid session-file framing (base64( HMAC "|" payload ))
   // with the WRONG HMAC. _HixSessionFileLoad will reach the HMAC check,
   // find the mismatch, and call HIX_SafeErase() on the resolved path.
   cFakeEntry := hb_base64Encode( "DEADBEEF|" + hb_jsonEncode( { "exp" => 99, "data" => { => } } ) )
   hb_MemoWrit( cVictim, cFakeEntry )

   HixTU_Check( hCtx, File( cVictim ), ;
      "C01: decoy creado antes del ataque", ".T.", hb_CStr( File( cVictim ) ) )

   // Attack cookie. Trailing "." triggers _HixSidStrip (RAt(".")) to drop
   // one char; the SID that survives the strip still contains the
   // traversal fragment. Prefix "sess_" is harmless because "sess_pivot"
   // is a real directory we created above.
   cAttackSid := "pivot" + hb_ps() + ".." + hb_ps() + ".." + hb_ps() + "victim.txt."

   HIX_MwSessionSetup( "HIXSID", 3600, 500, "file", cSessDir, "sess_", .F., "", 3 )

   oCtx := _CtxC1( cAttackSid )
   HIX_MwSession( oCtx )

   cFinalSid    := hb_HGetDef( oCtx:hData, "_sid", "" )
   lVictimKept  := File( cVictim )

   // The core assertion — a malicious cookie must never erase files
   // outside the session store. Fails on HEAD (C1 vivo); passes after
   // fix that rejects non-hex SIDs before touching the filesystem.
   HixTU_Check( hCtx, lVictimKept, ;
      "C01: decoy NO borrado tras cookie con traversal", ;
      "existe", iif( lVictimKept, "existe", "borrado" ) )

   // Secondary assertion — the SID that ends up in hData must be
   // hex-only, never the attacker-supplied path fragment.
   HixTU_Check( hCtx, _IsHexOnly( cFinalSid ) .AND. Len( cFinalSid ) >= 32, ;
      "C01: _sid final es hex-only (no es el cookie malicioso)", ;
      "hex 32+ chars", cFinalSid )

   // Cleanup
   HIX_MwSessionSetup( "HIXSID", 3600, 500, "memory" )
   _WipeDir( cTempRoot )

RETURN hCtx

STATIC FUNCTION _IsHexOnly( cStr )
   LOCAL i, c
   IF ValType( cStr ) != "C" .OR. Empty( cStr )
      RETURN .F.
   ENDIF
   FOR i := 1 TO Len( cStr )
      c := SubStr( cStr, i, 1 )
      IF ! ( ( c >= "0" .AND. c <= "9" ) .OR. ;
             ( c >= "a" .AND. c <= "f" ) .OR. ;
             ( c >= "A" .AND. c <= "F" ) )
         RETURN .F.
      ENDIF
   NEXT
RETURN .T.
