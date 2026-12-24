/*-----------------------------------------------------------
  File ......: hix_config.prg
  Author.....: Carles Aubia (Charly 9000)
  Created....: 2026-06-30
  Modified...: 2026-06-30
  Version....: 1.0.0
  Description: HIX server configuration — JSON backed.
               Single source of truth: hix.json at hb_DirBase().
  Usage      : HIX_LoadConfig()                  -> read/seed file
               HIX_GetConfig()                   -> full hash
               HIX_GetConfig( cSection )         -> section hash
               HIX_GetConfig( cSection, cKey )   -> scalar (throws)
               HIX_SetConfig( hCfg )             -> replace in memory
               HIX_SaveConfig( [hCfg] )          -> persist to file
  Notes      : Defaults & validation live in hix_config_data.prg.
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/
#INCLUDE 'error.ch'
#INCLUDE 'hix_logger.ch'
#INCLUDE 'hbdyn.ch'

STATIC s_hConfig      := { => }
STATIC s_mtxSave      := NIL
STATIC s_pKernel32    := NIL

// [A-05] Flag levantado por HIX_LoadConfig cuando el JSON existe
// pero no parsea. El boot gate en THixServer:Start lo lee en env=prod
// para rechazar el bind: config corrupta nunca debe degradar a defaults
// silenciosamente en producción. El flag se resetea en cada LoadConfig.
STATIC s_lCorrupt     := .F.

INIT PROCEDURE _HixConfigGlobalInit()
   s_mtxSave := hb_mutexCreate()
#if defined( __PLATFORM__WINDOWS )
   s_pKernel32 := hb_LibLoad( "kernel32.dll" )
#endif
RETURN

// ------------------------------------------------------------------ //
// HIX_FileConfig — absolute path of hix.json
// ------------------------------------------------------------------ //
FUNCTION HIX_FileConfig() ; RETURN hb_DirBase() + 'hix.json'

// ------------------------------------------------------------------ //
// HIX_GetConfig — polymorphic access
// ()                    -> whole hash
// ( cSection )          -> section hash (throws if missing)
// ( cSection, cKey )    -> scalar value (throws if missing)
// ------------------------------------------------------------------ //
FUNCTION HIX_GetConfig( cSection, cKey )

   LOCAL nArgs := PCount()

   IF nArgs == 0

      RETURN s_hConfig

   ENDIF

   IF ! hb_IsHash( s_hConfig ) .OR. ! hb_HHasKey( s_hConfig, cSection )

      _HixConfigCrash( 'section not found: [' + hb_CStr( cSection ) + ']' )

   ENDIF

   IF nArgs == 1

      RETURN s_hConfig[ cSection ]

   ENDIF

   IF ! hb_HHasKey( s_hConfig[ cSection ], cKey )

      _HixConfigCrash( 'key not found: [' + hb_CStr( cSection ) + '].' + hb_CStr( cKey ) )

   ENDIF

RETURN s_hConfig[ cSection ][ cKey ]

// ------------------------------------------------------------------ //
// HIX_SetConfig — replace the in-memory hash
// ------------------------------------------------------------------ //
FUNCTION HIX_SetConfig( hCfg )

   IF hb_IsHash( hCfg )

      s_hConfig := hCfg

   ENDIF

RETURN NIL

// ------------------------------------------------------------------ //
// [A-05] HIX_ConfigLoadedCorrupt — .T. si la última carga vio
// un hix.json existente pero no parseable. El boot gate en
// THixServer:Start lo consulta en env=prod para rechazar el bind.
// Un LoadConfig posterior con JSON válido lo resetea a .F.
// ------------------------------------------------------------------ //
FUNCTION HIX_ConfigLoadedCorrupt() ; RETURN s_lCorrupt

// ------------------------------------------------------------------ //
// [A-05] Test hook — fija el flag para que el boot gate se
// pueda ejercitar sin tener que corromper un fichero real.
// Devuelve el valor previo.
// ------------------------------------------------------------------ //
FUNCTION HIX_ConfigSetCorruptForTest( lNew )

   LOCAL lPrev := s_lCorrupt

   IF HB_ISLOGICAL( lNew )
      s_lCorrupt := lNew
   ENDIF

RETURN lPrev

// ------------------------------------------------------------------ //
// HIX_LoadConfig — load hix.json into memory.
// If file missing -> seed from defaults and persist.
// If file present -> parse, validate, re-persist if validation
// added/changed any key (MD5 round-trip).
// ------------------------------------------------------------------ //
FUNCTION HIX_LoadConfig( cFile, lForce )

   LOCAL hCfg := { => }
   LOCAL cRaw, nHeader, cMacIni, cMacEnd
   LOCAL cCorrupt
   LOCAL lExplicit := ( PCount() >= 1 .AND. ValType( cFile ) == "C" )  // [A3.4.1] != NIL fails with SET EXACT OFF

   hb_default( @cFile,  HIX_FileConfig() )
   hb_default( @lForce, .F. )

// Idempotente: si ya hay config cargada y no se pidio fichero
// explicito ni recarga forzada, devolver la actual sin tocar disco.

   IF ! lForce .AND. ! lExplicit .AND. hb_IsHash( s_hConfig ) .AND. Len( s_hConfig ) > 0

      RETURN s_hConfig

   ENDIF

// [A-05] Reset del flag en cada carga real. Una carga posterior
// válida debe limpiar un corrupto previo; en reload forzado también.
   s_lCorrupt := .F.

   IF ! File( cFile )

      hCfg := HIX_InitDefault()
      HIX_SetConfig( hCfg )
      HIX_SaveConfig( hCfg, cFile )

      RETURN hCfg

   ENDIF

   cRaw := hb_MemoRead( cFile )

// Strip optional /* ... */ header
   nHeader := At( '*/' + Chr( 13 ) + Chr( 10 ), cRaw )

   IF nHeader == 0

      nHeader := At( '*/' + Chr( 10 ), cRaw )

      IF nHeader > 0

         cRaw := SubStr( cRaw, nHeader + Len( '*/' + Chr( 10 ) ) )

      ENDIF

   ELSE
      cRaw := SubStr( cRaw, nHeader + Len( '*/' + Chr( 13 ) + Chr( 10 ) ) )

   ENDIF

   hCfg := hb_jsonDecode( cRaw )

   IF ! hb_IsHash( hCfg )

// [A-05] Corrupt JSON: preserve original by renaming to
// <file>.corrupt-<unix-ts>. Fall back to defaults in memory only —
// never overwrite the operator's bytes silently. El flag s_lCorrupt
// queda activo para que el boot gate en Start() rechace el bind en
// env=prod (segunda pasada A-05: no arrancar con defaults).
      le( "HIX_LoadConfig: JSON invalido en '" + cFile + "'" )
      s_lCorrupt := .T.

      cCorrupt := cFile + ".corrupt-" + hb_NToS( Int( hb_TToSec( hb_DateTime() ) ) )
      IF FRename( cFile, cCorrupt ) == 0
         lw( "HIX_LoadConfig: backup en '" + cCorrupt + "' — usando defaults en memoria" )
      ELSE
         le( "HIX_LoadConfig: no se pudo renombrar '" + cFile + "' — defaults solo en memoria" )
      ENDIF

      hCfg := HIX_InitDefault()
      HIX_SetConfig( hCfg )

      RETURN hCfg

   ENDIF

// Merge user values over defaults & coerce types
   cMacIni := hb_MD5( hb_jsonEncode( hCfg ) )
   hCfg    := HIX_ValidConfig( hCfg )
   cMacEnd := hb_MD5( hb_jsonEncode( hCfg ) )

// Set first so SaveConfig can pull from memory if needed
   HIX_SetConfig( hCfg )

// Persist back if validation injected defaults

   IF cMacIni <> cMacEnd

      HIX_SaveConfig( hCfg, cFile )

   ENDIF

RETURN hCfg

// ------------------------------------------------------------------ //
// HIX_SaveConfig — write JSON with header.
// [A6] Atomic: write to <file>.tmp then rename over the target so readers
// never see a half-written file. A process-wide mutex serializes writers
// to avoid two threads racing on the same .tmp.
// ------------------------------------------------------------------ //
FUNCTION HIX_SaveConfig( hCfg, cFile )

   LOCAL cOut
   LOCAL cTmp
   LOCAL lOk := .F.
   LOCAL cEol := Chr( 13 ) + Chr( 10 )
   LOCAL cHeader := '/* ----------------------------------------------' + cEol + ;
                     ' | hix.json -- HIX Web Server Configuration' + cEol + ;
                     ' | Auto-generated. Edit values, keep structure.' + cEol + ;
                     ' * ---------------------------------------------- */' + cEol

   IF ! hb_IsHash( hCfg )

      hCfg := s_hConfig

   ENDIF

   cOut := cHeader + hb_jsonEncode( hCfg, .T. )

   hb_default( @cFile, HIX_FileConfig() )

   cTmp := cFile + ".tmp"

   IF s_mtxSave != NIL
      hb_mutexLock( s_mtxSave )
   ENDIF

   DO WHILE .T.

      IF ! hb_MemoWrit( cTmp, cOut )
         le( "HIX_SaveConfig: no se pudo escribir '" + cTmp + "'" )
         EXIT
      ENDIF

      IF ! _HixAtomicRename( cTmp, cFile )
         le( "HIX_SaveConfig: no se pudo renombrar '" + cTmp + "' -> '" + cFile + "'" )
         FErase( cTmp )
         EXIT
      ENDIF

      lOk := .T.
      EXIT

   ENDDO

   IF s_mtxSave != NIL
      hb_mutexUnlock( s_mtxSave )
   ENDIF

RETURN lOk

// ------------------------------------------------------------------ //
// _HixAtomicRename — atomic rename-replace cross-platform.
// Windows: MoveFileExA(src, dst, MOVEFILE_REPLACE_EXISTING|
//                      MOVEFILE_WRITE_THROUGH).
// POSIX:   rename() es atómico sobre destino existente -> FRename.
// ------------------------------------------------------------------ //
#define MOVEFILE_REPLACE_EXISTING  0x1
#define MOVEFILE_WRITE_THROUGH     0x8

STATIC FUNCTION _HixAtomicRename( cSrc, cDst )

#if defined( __PLATFORM__WINDOWS )
   LOCAL nRc

   IF s_pKernel32 != NIL
      nRc := hb_DynCall( { "MoveFileExA", s_pKernel32, ;
                           hb_bitOr( HB_DYN_CTYPE_INT, HB_DYN_CALLCONV_STDCALL ), ;
                           HB_DYN_CTYPE_CHAR_PTR, HB_DYN_CTYPE_CHAR_PTR, HB_DYN_CTYPE_INT }, ;
                         cSrc, cDst, ;
                         hb_bitOr( MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH ) )
      RETURN hb_bitAnd( nRc, 0xFF ) != 0
   ENDIF

   // Fallback: delete + rename (no atómico, última opción).
   IF File( cDst ) ; FErase( cDst ) ; ENDIF
RETURN FRename( cSrc, cDst ) == 0
#else
RETURN FRename( cSrc, cDst ) == 0
#endif

// ------------------------------------------------------------------ //
// _HixConfigCrash — hard error for missing section/key.
// Throwable, atrapable con TRY/CATCH.
// ------------------------------------------------------------------ //
STATIC PROCEDURE _HixConfigCrash( cMsg )

   LOCAL oErr := ErrorNew()

   oErr:severity    := ES_ERROR
   oErr:subSystem   := 'HIX_CONFIG'
   oErr:genCode     := EG_ARG
   oErr:description := 'HIX_GetConfig: ' + cMsg
   oErr:canRetry    := .F.
   oErr:canDefault  := .F.

   Eval( ErrorBlock(), oErr )

RETURN
