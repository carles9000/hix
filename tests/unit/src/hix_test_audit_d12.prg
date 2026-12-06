/*-----------------------------------------------------------
  File ......: hix_test_audit_d12.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D12 — body
               truncado entregado al handler.

               Patron antes del fix:
                 Cliente envia Content-Length: 1024 pero cierra
                 tras 200 bytes. ReadBody acumulaba los bytes
                 recibidos, marcaba nReadError=TRUNCATED pero
                 asignaba cData (parcial) a ::cBody. El handler
                 veia un body a medio llegar y lo podia
                 interpretar como JSON valido parcial, multipart
                 cortado, form-urlencoded truncado, etc.

               Fix v2.5.26 (dos capas):
                 1) ReadBody descarta cData parcial -> cBody=""
                    cuando detecta truncamiento.
                 2) worker_http hace ReadBody pre-dispatch para
                    POST/PUT/PATCH con CL>0; si TRUNCATED,
                    responde 400 sin invocar al handler.

  Usage      : ./app.exe --cli Audit/D12
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD12_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD12( hCtx, "D12.readbody.truncated.discards",   {|| _D12_DiscardsPartial(   hCtx ) } )
      _SafeD12( hCtx, "D12.readbody.full.body.intact",     {|| _D12_FullBodyIntact(    hCtx ) } )
      _SafeD12( hCtx, "D12.readbody.sets.truncated.flag",  {|| _D12_FlagSet(           hCtx ) } )
      _SafeD12( hCtx, "D12.readbody.keep.alive.closed",    {|| _D12_KeepAliveClosed(   hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD12( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )

//
// Setup: par TCP loopback. Devuelve { hServer, hClient, hAccepted }.
// El cliente es la "escritura del navegador", el aceptado se envuelve en
// un THixIO para simular lo que ve el worker HIX.
//
STATIC FUNCTION _MakePair( nPort )

   LOCAL hServer, hClient, hAccepted

   hServer := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketSetReuseAddr( hServer, .T. )
   hb_socketBind( hServer, { HB_SOCKET_AF_INET, "127.0.0.1", nPort } )
   hb_socketListen( hServer, 1 )

   hClient := hb_socketOpen( HB_SOCKET_AF_INET, HB_SOCKET_PT_STREAM )
   hb_socketConnect( hClient, { HB_SOCKET_AF_INET, "127.0.0.1", nPort }, 2000 )

   hAccepted := hb_socketAccept( hServer, 2000 )

RETURN { hServer, hClient, hAccepted }


//
// Construye un THixRequest manualmente parseado (saltandose Parse para no
// depender del socket real del lado accepted). Deja Content-Length fijo
// y oIO envolviendo el socket aceptado.
//
STATIC FUNCTION _MakeTruncReq( oIO, nContentLength )

   LOCAL oReq := THixRequest():New( oIO, "127.0.0.1", .F. )

   oReq:cMethod   := "POST"
   oReq:cPath     := "/d12"
   oReq:hHeaders  := { "content-length" => hb_NToS( nContentLength ) }
   oReq:lKeepAlive := .T.
   oReq:cBody     := NIL      // forzar ruta lazy

RETURN oReq


// --------------------------------------------------------------------
// D12.readbody.truncated.discards — peer envia 100 bytes pero anuncia
// 500. ReadBody debe devolver "" (no los 100 parciales).
// --------------------------------------------------------------------
STATIC PROCEDURE _D12_DiscardsPartial( hCtx )

   LOCAL aPair, oIO, oReq, cBody, cSent

   aPair := _MakePair( 19121 )
   oIO   := THixIO():New( aPair[ 3 ] )

   // Cliente envia 100 bytes y cierra -> peer close mientras CL anuncia 500.
   cSent := Replicate( "A", 100 )
   hb_socketSend( aPair[ 2 ], cSent )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq := _MakeTruncReq( oIO, 500 )

   cBody := oReq:ReadBody()

   HixTU_Check( hCtx, Empty( cBody ), ;
      "D12: ReadBody con body truncado devuelve '' (no bytes parciales)", ;
      "''", ;
      "len=" + hb_NToS( Len( cBody ) ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// --------------------------------------------------------------------
// D12.readbody.full.body.intact — regresion: body completo pasa sin
// tocar el flag TRUNCATED ni descartar nada.
// --------------------------------------------------------------------
STATIC PROCEDURE _D12_FullBodyIntact( hCtx )

   LOCAL aPair, oIO, oReq, cBody, cSent

   aPair := _MakePair( 19122 )
   oIO   := THixIO():New( aPair[ 3 ] )

   cSent := "name=alice&age=30"      // 17 bytes
   hb_socketSend( aPair[ 2 ], cSent )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq := _MakeTruncReq( oIO, Len( cSent ) )

   cBody := oReq:ReadBody()

   HixTU_Check( hCtx, cBody == cSent, ;
      "D12: ReadBody con body completo devuelve bytes intactos", ;
      cSent, ;
      iif( cBody == NIL, "NIL", cBody ) )

   HixTU_Check( hCtx, oReq:nReadError == HIX_REQ_ERR_NONE, ;
      "D12: body completo NO levanta nReadError", ;
      hb_NToS( HIX_REQ_ERR_NONE ), ;
      hb_NToS( oReq:nReadError ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// --------------------------------------------------------------------
// D12.readbody.sets.truncated.flag — en truncamiento, nReadError
// debe quedar en HIX_REQ_ERR_TRUNCATED (para que el worker pre-dispatch
// pueda decidir 400).
// --------------------------------------------------------------------
STATIC PROCEDURE _D12_FlagSet( hCtx )

   LOCAL aPair, oIO, oReq

   aPair := _MakePair( 19123 )
   oIO   := THixIO():New( aPair[ 3 ] )

   hb_socketSend( aPair[ 2 ], Replicate( "x", 10 ) )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq := _MakeTruncReq( oIO, 200 )

   oReq:ReadBody()

   HixTU_Check( hCtx, oReq:nReadError == HIX_REQ_ERR_TRUNCATED, ;
      "D12: nReadError == HIX_REQ_ERR_TRUNCATED tras truncamiento", ;
      hb_NToS( HIX_REQ_ERR_TRUNCATED ), ;
      hb_NToS( oReq:nReadError ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN


// --------------------------------------------------------------------
// D12.readbody.keep.alive.closed — tras truncamiento keep-alive cae
// a .F. para no contaminar el socket con bytes residuales del siguiente
// request pipelined.
// --------------------------------------------------------------------
STATIC PROCEDURE _D12_KeepAliveClosed( hCtx )

   LOCAL aPair, oIO, oReq

   aPair := _MakePair( 19124 )
   oIO   := THixIO():New( aPair[ 3 ] )

   hb_socketSend( aPair[ 2 ], Replicate( "y", 50 ) )
   hb_socketShutdown( aPair[ 2 ], HB_SOCKET_SHUT_WR )

   oReq := _MakeTruncReq( oIO, 300 )

   oReq:ReadBody()

   HixTU_Check( hCtx, ! oReq:lKeepAlive, ;
      "D12: lKeepAlive=.F. tras truncamiento (RFC 9112 §6.1)", ;
      ".F.", ;
      iif( oReq:lKeepAlive, ".T. (bug)", ".F." ) )

   hb_socketClose( aPair[ 2 ] )
   hb_socketClose( aPair[ 3 ] )
   hb_socketClose( aPair[ 1 ] )

RETURN
