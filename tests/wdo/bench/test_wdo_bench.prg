/*-----------------------------------------------------------
  File ......: test_wdo_bench.prg
  Author.....: Charly 9000
  Created....: 2026-12-06
  Modified...: 2026-12-06
  Version....: 1.0.0
  Description: WDO Unified Benchmark - MySQL / PG / SQLite3
               5 workloads x SSL + plain comparison.
  Usage      : go_bench_msvc64.bat [--cli] [--mode=ssl|plain|both]
  Notes      : Env vars: BENCH_MODE (ssl|plain|both, default:ssl),
               BENCH_THREADS (20), BENCH_QUERIES (100),
               BENCH_POOL (10), BENCH_TIMEOUT_MS (15000),
               BENCH_S3_KEY (bench-secret),
               WDO_MYSQL_HOST/USER/PWD/DB/PORT/SSL_CA,
               WDO_PG_HOST/USER/PWD/DB/PORT
 -----------------------------------------------------------*/

#include "hix_const.ch"
#include "hbdyn.ch"

// Column indices in result matrix
#define BCOL_MY_P    1    // MySQL plain
#define BCOL_MY_S    2    // MySQL SSL
#define BCOL_PG_P    3    // PG plain
#define BCOL_PG_S    4    // PG SSL
#define BCOL_S3_P    5    // SQLite3 plain
#define BCOL_S3_C    6    // SQLite3 SQLCipher
#define BCOL_COUNT   6

#define BW_COUNT     5    // number of workloads

// Pool registry keys
#define BPOOL_MY_P   "BENCH_MY_P"
#define BPOOL_MY_S   "BENCH_MY_S"
#define BPOOL_PG_P   "BENCH_PG_P"
#define BPOOL_PG_S   "BENCH_PG_S"
#define BPOOL_S3_P   "BENCH_S3_P"
#define BPOOL_S3_C   "BENCH_S3_C"

STATIC sc_sHost_My := "127.0.0.1"
STATIC sc_sUser_My := "harbour"
STATIC sc_sPwd_My  := "hb1234"
STATIC sc_sDb_My   := "employees"
STATIC sc_nPort_My := 3306
STATIC sc_sCa_My   := ""

STATIC sc_sHost_Pg := "127.0.0.1"
STATIC sc_sUser_Pg := "postgres"
STATIC sc_sPwd_Pg  := "postgres"
STATIC sc_sDb_Pg   := "postgres"
STATIC sc_nPort_Pg := 5432

STATIC sc_nThreads  := 10
STATIC sc_nQueries  := 100
STATIC sc_nPool     := 5
STATIC sc_nTimeout  := 5000
STATIC sc_sMode     := "both"
STATIC sc_sS3Key    := "bench-secret"

PROCEDURE Main( ... )
   LOCAL i, cArg, cEnv

   cEnv := GetEnv("WDO_MYSQL_HOST")   ; IF !Empty(cEnv) ; sc_sHost_My := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_MYSQL_USER")   ; IF !Empty(cEnv) ; sc_sUser_My := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_MYSQL_PWD")    ; IF !Empty(cEnv) ; sc_sPwd_My  := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_MYSQL_DB")     ; IF !Empty(cEnv) ; sc_sDb_My   := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_MYSQL_PORT")   ; IF !Empty(cEnv) ; sc_nPort_My := Val(cEnv) ; ENDIF
   cEnv := GetEnv("WDO_MYSQL_SSL_CA") ; IF !Empty(cEnv) ; sc_sCa_My   := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_PG_HOST")      ; IF !Empty(cEnv) ; sc_sHost_Pg := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_PG_USER")      ; IF !Empty(cEnv) ; sc_sUser_Pg := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_PG_PWD")       ; IF !Empty(cEnv) ; sc_sPwd_Pg  := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_PG_DB")        ; IF !Empty(cEnv) ; sc_sDb_Pg   := cEnv      ; ENDIF
   cEnv := GetEnv("WDO_PG_PORT")      ; IF !Empty(cEnv) ; sc_nPort_Pg := Val(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_THREADS")    ; IF !Empty(cEnv) ; sc_nThreads := Val(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_QUERIES")    ; IF !Empty(cEnv) ; sc_nQueries := Val(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_POOL")       ; IF !Empty(cEnv) ; sc_nPool    := Val(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_TIMEOUT_MS") ; IF !Empty(cEnv) ; sc_nTimeout := Val(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_MODE")       ; IF !Empty(cEnv) ; sc_sMode    := Lower(cEnv) ; ENDIF
   cEnv := GetEnv("BENCH_S3_KEY")     ; IF !Empty(cEnv) ; sc_sS3Key   := cEnv      ; ENDIF

   FOR i := 1 TO PCount()
      cArg := Lower(hb_PValue(i))
      IF Left(cArg, 7) == "--mode="
         sc_sMode := SubStr(cArg, 8)
      ELSEIF cArg == "--mode" .AND. i < PCount()
         sc_sMode := Lower(hb_PValue(i + 1))
      ENDIF
   NEXT

   _RunBench()

   IF PCount() == 0
      Inkey(0)
   ENDIF
RETURN

// ----------------------------------------------------------------

PROCEDURE _RunBench()
   LOCAL aResults, i, j
   LOCAL cTmp, cS3Pf, cS3Cf
   LOCAL lDoSsl, lDoPlain
   LOCAL hTimerLib

   lDoSsl   := ( sc_sMode == "ssl"  .OR. sc_sMode == "both" )
   lDoPlain := ( sc_sMode == "plain" .OR. sc_sMode == "both" )

   hTimerLib := _HiResBegin()   // set 1ms timer resolution on Windows

   cTmp  := hb_DirTemp()
   cS3Pf := cTmp + "wdo_bp_" + hb_NToS(hb_MilliSeconds()) + ".db"
   cS3Cf := cTmp + "wdo_bc_" + hb_NToS(hb_MilliSeconds() + 1) + ".db"

   aResults := Array(BW_COUNT)
   FOR i := 1 TO BW_COUNT
      aResults[i] := Array(BCOL_COUNT)
      FOR j := 1 TO BCOL_COUNT
         aResults[i][j] := _SkipResult()
      NEXT
   NEXT

   OutStd( hb_eol() + "WDO BENCHMARK  " + hb_TSToStr(hb_DateTime()) + hb_eol() )
   OutStd( "Threads:" + hb_NToS(sc_nThreads) + " | Queries/thread:" + hb_NToS(sc_nQueries) + ;
           " | Total:" + hb_NToS(sc_nThreads * sc_nQueries) + "/workload | Mode: " + sc_sMode + hb_eol() )

   IF lDoSsl
      OutStd( hb_eol() + "--- SSL / Encrypted ---" + hb_eol() )
      _RunPass( "ssl", aResults, cS3Cf )
   ENDIF

   IF lDoPlain
      OutStd( hb_eol() + "--- Plain / Unencrypted ---" + hb_eol() )
      _RunPass( "plain", aResults, cS3Pf )
   ENDIF

   _PrintTable( aResults, lDoSsl, lDoPlain )
   _HiResEnd( hTimerLib )

   IF hb_FileExists(cS3Pf)         ; FErase(cS3Pf)         ; ENDIF
   IF hb_FileExists(cS3Pf + "-wal"); FErase(cS3Pf + "-wal"); ENDIF
   IF hb_FileExists(cS3Pf + "-shm"); FErase(cS3Pf + "-shm"); ENDIF
   IF hb_FileExists(cS3Cf)         ; FErase(cS3Cf)         ; ENDIF
   IF hb_FileExists(cS3Cf + "-wal"); FErase(cS3Cf + "-wal"); ENDIF
   IF hb_FileExists(cS3Cf + "-shm"); FErase(cS3Cf + "-shm"); ENDIF
RETURN

PROCEDURE _RunPass( cMode, aResults, cS3File )
   LOCAL lSsl, lOk
   LOCAL cMyPool, cPgPool, cS3Pool
   LOCAL bErrSilent
   LOCAL oErr

   lSsl      := ( cMode == "ssl" )
   cMyPool   := iif( lSsl, BPOOL_MY_S, BPOOL_MY_P )
   cPgPool   := iif( lSsl, BPOOL_PG_S, BPOOL_PG_P )
   cS3Pool   := iif( lSsl, BPOOL_S3_C, BPOOL_S3_P )
   bErrSilent := {|oE, oC| ( oE ), ( oC ), .T. }

   // --- PostgreSQL (first — no hang risk) ---
   OutStd( "  PG (" + cMode + ")... " )
   TRY
      lOk := WDO_InitPoolPgEx( cPgPool, { ;
         "host"       => sc_sHost_Pg,                              ;
         "user"       => sc_sUser_Pg,                              ;
         "pwd"        => sc_sPwd_Pg,                               ;
         "db"         => sc_sDb_Pg,                                ;
         "port"       => sc_nPort_Pg,                              ;
         "pool_size"  => sc_nPool,                                 ;
         "timeout_ms" => sc_nTimeout,                              ;
         "sslmode"       => iif( lSsl, "require", "disable" ),     ;
         "berror_block"  => bErrSilent } )
   CATCH oErr
      HB_SYMBOL_UNUSED(oErr)
      lOk := .F.
   END
   IF lOk
      OutStd( "OK" + hb_eol() )
      _SetupTable(cPgPool)
      _RunAllWorkloads( cPgPool, aResults, iif(lSsl, BCOL_PG_S, BCOL_PG_P) )
      _DropTable(cPgPool)
      WDO_UnregisterPool(cPgPool)
   ELSE
      OutStd( "SKIP" + hb_eol() )
   ENDIF

   // --- SQLite3 ---
   OutStd( "  SQLite3 (" + cMode + ")... " )
   TRY
      lOk := WDO_InitSqlite3Ex( cS3Pool, { ;
         "file"            => cS3File,                                ;
         "create"          => .T.,                                    ;
         "journal_mode"    => "WAL",                                  ;
         "synchronous"     => "NORMAL",                               ;
         "foreign_keys"    => .F.,                                    ;
         "busy_timeout_ms" => 5000,                                   ;
         "pool_size"       => 1,                                       ;
         "timeout_ms"      => sc_nTimeout,                            ;
         "key"             => iif( lSsl, sc_sS3Key, "" ),            ;
         "berror_block"    => bErrSilent } )
   CATCH oErr
      HB_SYMBOL_UNUSED(oErr)
      lOk := .F.
   END
   IF lOk
      OutStd( "OK" + hb_eol() )
      _SetupTable(cS3Pool)
      _RunAllWorkloads( cS3Pool, aResults, iif(lSsl, BCOL_S3_C, BCOL_S3_P) )
      _DropTable(cS3Pool)
      WDO_EndSqlite3(cS3Pool)
   ELSE
      OutStd( "SKIP" + hb_eol() )
   ENDIF

   // --- MySQL (last — SSL uses watchdog to avoid infinite hang) ---
   OutStd( "  MySQL (" + cMode + ")... " )
   IF lSsl
      // SSL handshake in libmariadb/libmysql has no built-in timeout.
      // Run init in a background thread; wait at most 8 s via mutexSubscribe.
      lOk := _MysqlInitWithTimeout( cMyPool, { ;
         "host"              => sc_sHost_My,  ;
         "user"              => sc_sUser_My,  ;
         "pwd"               => sc_sPwd_My,   ;
         "db"                => sc_sDb_My,    ;
         "port"              => sc_nPort_My,  ;
         "pool_size"         => 1,            ;
         "timeout_ms"        => sc_nTimeout,  ;
         "connect_timeout_s" => 5,            ;
         "read_timeout_s"    => 5,            ;
         "driver"            => "MARIADB",    ;
         "ssl_mode"          => "require",    ;
         "ssl_ca"            => sc_sCa_My,    ;
         "berror_block"      => bErrSilent }, 8 )
   ELSE
      lOk := WDO_InitPoolMySqlEx( cMyPool, { ;
         "host"              => sc_sHost_My,  ;
         "user"              => sc_sUser_My,  ;
         "pwd"               => sc_sPwd_My,   ;
         "db"                => sc_sDb_My,    ;
         "port"              => sc_nPort_My,  ;
         "pool_size"         => sc_nPool,     ;
         "timeout_ms"        => sc_nTimeout,  ;
         "connect_timeout_s" => 5,            ;
         "read_timeout_s"    => 5,            ;
         "driver"            => "MYSQL",      ;
         "berror_block"      => bErrSilent } )
   ENDIF
   IF lOk
      OutStd( "OK" + hb_eol() )
      _SetupTable(cMyPool)
      _RunAllWorkloads( cMyPool, aResults, iif(lSsl, BCOL_MY_S, BCOL_MY_P) )
      _DropTable(cMyPool)
      WDO_UnregisterPool(cMyPool)
   ELSE
      OutStd( "SKIP" + hb_eol() )
   ENDIF
RETURN

// Runs WDO_InitPoolMySqlEx in a background thread, waits at most nSec seconds.
// Returns .T. if the pool connected in time, .F. if failed or timed out.
FUNCTION _MysqlInitWithTimeout( cKey, hParams, nSec )
   LOCAL hMutex  := hb_mutexCreate()
   LOCAL lResult := .F.

   hb_threadStart( {|| _MySqlConnWorker(hMutex, cKey, hParams) } )

   IF hb_mutexSubscribe( hMutex, nSec, @lResult )
      RETURN lResult
   ENDIF
   OutStd( "TIMEOUT(" + hb_NToS(nSec) + "s)..." )
RETURN .F.

STATIC PROCEDURE _MySqlConnWorker( hMutex, cKey, hParams )
   LOCAL lR   := .F.
   LOCAL oErr
   TRY
      lR := WDO_InitPoolMySqlEx( cKey, hParams )
   CATCH oErr
      HB_SYMBOL_UNUSED(oErr)
   END
   hb_mutexNotify( hMutex, lR )
RETURN

PROCEDURE _SetupTable( cPool )
   LOCAL oConn, oErr
   oConn := WDO_Get(cPool)
   IF oConn == NIL ; RETURN ; ENDIF
   TRY
      oConn:Exec("DROP TABLE IF EXISTS wdo_bench")
      oConn:Exec("CREATE TABLE wdo_bench (val INTEGER)")
   CATCH oErr
      HB_SYMBOL_UNUSED(oErr)
   END
   WDO_ReleaseAllThread()
RETURN

PROCEDURE _DropTable( cPool )
   LOCAL oConn, oErr
   oConn := WDO_Get(cPool)
   IF oConn == NIL ; RETURN ; ENDIF
   TRY
      oConn:Exec("DROP TABLE IF EXISTS wdo_bench")
   CATCH oErr
      HB_SYMBOL_UNUSED(oErr)
   END
   WDO_ReleaseAllThread()
RETURN

PROCEDURE _RunAllWorkloads( cPool, aResults, nCol )
   LOCAL nW
   LOCAL aWorks := { ;
      {|oC| _W1(oC) }, ;
      {|oC| _W2(oC) }, ;
      {|oC| _W3(oC) }, ;
      {|oC| _W4(oC) }, ;
      {|oC| _W5(oC) }  }
   LOCAL aLabels := { "W1 SELECT 1   ", "W2 INSERT raw ", ;
                      "W3 Prep SELECT", "W4 Prep INSERT", "W5 Transaction" }

   FOR nW := 1 TO BW_COUNT
      OutStd( "    " + aLabels[nW] + "..." )
      aResults[nW][nCol] := _RunWorkload( cPool, aWorks[nW] )
      OutStd( " " + _FmtQps(aResults[nW][nCol]["qps"]) + hb_eol() )
   NEXT
RETURN

// ----------------------------------------------------------------
// Core benchmark engine

FUNCTION _RunWorkload( cPool, bWork )
   LOCAL nThreads       := sc_nThreads
   LOCAL nQueries       := sc_nQueries
   LOCAL aThreadResults := Array(nThreads)
   LOCAL aThreads       := {}
   LOCAL i, hThr, nWallStart, nWallEnd, nWall
   LOCAL aTimes         := {}
   LOCAL aTi, nT
   LOCAL nErrors        := 0
   LOCAL nTotal, nQps, np50, np95, np99

   FOR i := 1 TO nThreads
      aThreadResults[i] := {}
   NEXT

   nWallStart := hb_MilliSeconds()

   FOR i := 1 TO nThreads
      AAdd( aThreads, hb_threadStart( ;
         {|idx, cp, bw, nq, ar| _BenchThread(idx, cp, bw, nq, ar)}, ;
         i, cPool, bWork, nQueries, aThreadResults ) )
   NEXT

   FOR EACH hThr IN aThreads
      hb_threadJoin(hThr)
   NEXT

   nWallEnd := hb_MilliSeconds()
   nWall    := (nWallEnd - nWallStart) / 1000.0

   FOR i := 1 TO nThreads
      aTi := aThreadResults[i]
      IF HB_ISARRAY(aTi)
         FOR EACH nT IN aTi
            IF nT < 0
               nErrors++
            ELSE
               AAdd(aTimes, nT)
            ENDIF
         NEXT
      ENDIF
   NEXT

   nTotal := Len(aTimes)
   nQps   := iif( nWall > 0, nTotal / nWall, 0 )

   ASort(aTimes)
   np50 := _Pct(aTimes, 50)
   np95 := _Pct(aTimes, 95)
   np99 := _Pct(aTimes, 99)

RETURN { "qps" => nQps, "p50" => np50, "p95" => np95, "p99" => np99, ;
         "errors" => nErrors, "skipped" => .F. }

STATIC PROCEDURE _BenchThread( nIdx, cPool, bWork, nQueries, aResults )
   LOCAL oConn, j, t0, t1, aTimes, oErr

   aTimes := {}
   oConn  := WDO_Get(cPool)

   IF oConn == NIL
      aResults[nIdx] := {}
      RETURN
   ENDIF

   FOR j := 1 TO nQueries
      t0 := hb_MilliSeconds()
      TRY
         Eval(bWork, oConn)
      CATCH oErr
         HB_SYMBOL_UNUSED(oErr)
         AAdd(aTimes, -1)
         LOOP
      END
      t1 := hb_MilliSeconds()
      AAdd(aTimes, t1 - t0)
   NEXT

   WDO_ReleaseAllThread()
   aResults[nIdx] := aTimes
RETURN

// ----------------------------------------------------------------
// Workloads

FUNCTION _W1( oConn )
   LOCAL oStmt
   oStmt := oConn:Query("SELECT 1")
   IF oStmt != NIL
      oStmt:Free()
   ENDIF
RETURN .T.

FUNCTION _W2( oConn )
   oConn:Exec("INSERT INTO wdo_bench(val) VALUES(1)")
RETURN .T.

FUNCTION _W3( oConn )
   LOCAL oStmt
   // SELECT 1 avoids bind-param incompatibilities across MySQL/PG/SQLite3
   oStmt := oConn:Prepare("SELECT 1")
   IF oStmt != NIL
      oStmt:Execute()
      oStmt:Free()
   ENDIF
RETURN .T.

FUNCTION _W4( oConn )
   LOCAL oStmt
   oStmt := oConn:Prepare("INSERT INTO wdo_bench(val) VALUES(?)")
   IF oStmt != NIL
      oStmt:BindParam(1, 1)
      oStmt:Execute()
      oStmt:Free()
   ENDIF
RETURN .T.

FUNCTION _W5( oConn )
RETURN oConn:Transaction({|o| o:Exec("INSERT INTO wdo_bench(val) VALUES(1)")})

// ----------------------------------------------------------------
// Output

PROCEDURE _PrintTable( aResults, lDoSsl, lDoPlain )
   LOCAL aColActive, aColNames
   LOCAL nW, nC, hR
   LOCAL cSep, cHdr, cRow
   LOCAL nCW := 18
   LOCAL nLW := 15
   LOCAL aLabels
   LOCAL nPlainQps, nSslQps, nOvhd
   LOCAL aOvhd

   aColNames := { "MySQL(plain)", "MySQL(SSL)", "PG(plain)", "PG(SSL)", "S3(plain)", "S3(cipher)" }
   aLabels   := { "W1 SELECT 1", "W2 INSERT", "W3 Prep.SEL", "W4 Prep.INS", "W5 Txn.INS" }

   IF lDoSsl .AND. lDoPlain
      aColActive := { BCOL_MY_P, BCOL_MY_S, BCOL_PG_P, BCOL_PG_S, BCOL_S3_P, BCOL_S3_C }
   ELSEIF lDoSsl
      aColActive := { BCOL_MY_S, BCOL_PG_S, BCOL_S3_C }
   ELSE
      aColActive := { BCOL_MY_P, BCOL_PG_P, BCOL_S3_P }
   ENDIF

   cSep := Replicate("-", nLW) + "+"
   FOR EACH nC IN aColActive
      cSep += Replicate("-", nCW) + "+"
   NEXT

   cHdr := _PadR("Workload", nLW) + "|"
   FOR EACH nC IN aColActive
      cHdr += _PadR(" " + aColNames[nC], nCW) + "|"
   NEXT

   OutStd( hb_eol() )
   OutStd( cHdr + hb_eol() )
   OutStd( cSep + hb_eol() )

   FOR nW := 1 TO BW_COUNT
      cRow := _PadR(aLabels[nW], nLW) + "|"
      FOR EACH nC IN aColActive
         hR := aResults[nW][nC]
         IF hR["skipped"]
            cRow += _PadR(" [SKIP]", nCW) + "|"
         ELSE
            cRow += _PadR(" " + _FmtQps(hR["qps"]), nCW) + "|"
         ENDIF
      NEXT
      OutStd( cRow + hb_eol() )

      cRow := _PadR("", nLW) + "|"
      FOR EACH nC IN aColActive
         hR := aResults[nW][nC]
         IF hR["skipped"]
            cRow += _PadR("", nCW) + "|"
         ELSE
            cRow += _PadR("  p50=" + _FmtMs(hR["p50"]) + "ms", nCW) + "|"
         ENDIF
      NEXT
      OutStd( cRow + hb_eol() )

      cRow := _PadR("", nLW) + "|"
      FOR EACH nC IN aColActive
         hR := aResults[nW][nC]
         IF hR["skipped"]
            cRow += _PadR("", nCW) + "|"
         ELSE
            cRow += _PadR("  p95=" + _FmtMs(hR["p95"]) + "ms", nCW) + "|"
         ENDIF
      NEXT
      OutStd( cRow + hb_eol() )

      OutStd( cSep + hb_eol() )
   NEXT

   // SSL overhead summary (mode=both only)
   IF lDoSsl .AND. lDoPlain
      aOvhd := { BCOL_MY_P => BCOL_MY_S, BCOL_PG_P => BCOL_PG_S, BCOL_S3_P => BCOL_S3_C }
      OutStd( "SSL overhead (W1 q/s):" + hb_eol() )
      _PrintOvhd( "  MySQL", aResults[1][BCOL_MY_P]["qps"], aResults[1][BCOL_MY_S]["qps"] )
      _PrintOvhd( "  PG   ", aResults[1][BCOL_PG_P]["qps"], aResults[1][BCOL_PG_S]["qps"] )
      _PrintOvhd( "  S3   ", aResults[1][BCOL_S3_P]["qps"], aResults[1][BCOL_S3_C]["qps"] )
   ENDIF

   OutStd( hb_eol() )
RETURN

PROCEDURE _PrintOvhd( cLabel, nPlain, nSsl )
   LOCAL cOvhd
   IF nPlain > 0 .AND. nSsl > 0
      cOvhd := hb_NToS( Int((nSsl - nPlain) / nPlain * 100) ) + "%"
   ELSE
      cOvhd := "N/A"
   ENDIF
   OutStd( cLabel + ": plain=" + _FmtQps(nPlain) + "  ssl=" + _FmtQps(nSsl) + ;
           "  overhead=" + cOvhd + hb_eol() )
RETURN

// ----------------------------------------------------------------
// Helpers

FUNCTION _SkipResult()
RETURN { "qps" => 0, "p50" => 0, "p95" => 0, "p99" => 0, "errors" => 0, "skipped" => .T. }

FUNCTION _Pct( aTimes, nPct )
   LOCAL n := Len(aTimes), nIdx
   IF n == 0
      RETURN 0
   ENDIF
   nIdx := Max(1, Min(n, Int(n * nPct / 100)))
RETURN aTimes[nIdx]

FUNCTION _FmtQps( n )
   LOCAL cN, cOut, i, nLen
   IF n <= 0
      RETURN "N/A"
   ENDIF
   cN   := hb_NToS(Int(n))
   cOut := ""
   nLen := Len(cN)
   FOR i := 1 TO nLen
      IF i > 1 .AND. (nLen - i + 1) % 3 == 0
         cOut += ","
      ENDIF
      cOut += SubStr(cN, i, 1)
   NEXT
RETURN cOut + " q/s"

FUNCTION _FmtMs( n )
   LOCAL nRnd
   IF n == 0 ; RETURN "0.00" ; ENDIF
   nRnd := Int(n * 100 + 0.5) / 100
RETURN hb_NToS(nRnd)

FUNCTION _PadR( c, n )
   IF Len(c) >= n
      RETURN Left(c, n)
   ENDIF
RETURN c + Space(n - Len(c))

// ----------------------------------------------------------------
// High-resolution timer (Windows only)
// Sets system timer resolution to 1ms so hb_MilliSeconds() has
// 1ms precision instead of the default ~15ms (GetTickCount/timeGetTime).

STATIC FUNCTION _HiResBegin()
   LOCAL hLib := hb_LibLoad( "winmm.dll" )
   IF hLib != NIL
      hb_DynCall( { "timeBeginPeriod", hLib, ;
         hb_bitOr( HB_DYN_CTYPE_INT_UNSIGNED, HB_DYN_CALLCONV_STDCALL ), ;
         HB_DYN_CTYPE_INT_UNSIGNED }, 1 )
   ENDIF
RETURN hLib

STATIC PROCEDURE _HiResEnd( hLib )
   IF hLib != NIL
      hb_DynCall( { "timeEndPeriod", hLib, ;
         hb_bitOr( HB_DYN_CTYPE_INT_UNSIGNED, HB_DYN_CALLCONV_STDCALL ), ;
         HB_DYN_CTYPE_INT_UNSIGNED }, 1 )
      hb_LibFree( hLib )
   ENDIF
RETURN
