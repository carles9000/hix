/*-----------------------------------------------------------
  File ......: hix_test_audit_d14.prg
  Author.....: Charly 9000
  Created....: 2026-11-29
  Description: Regression test for audit finding D14 — headers
               > HIX_MAX_HEADER_SIZE sin CRLFCRLF cerraban la
               conexion silenciosamente.

               Patron antes del fix:
                 Cliente envia un flood de headers sin CRLFCRLF
                 (ej. cookie gigante o attacker-flood). ReadHeaders
                 hacia break del bucle al superar 8192 bytes y
                 devolvia NIL. THixRequest:Read marcaba
                 HIX_REQ_ERR_CLOSED. El worker cerraba el socket
                 sin responder. Un atacante no ve pistas; un cliente
                 legitimo con cookie larga no sabe que ha pasado.

               Fix v2.5.28:
                 1) THixIO expone lHeadersOverflow, puesto a .T. por
                    ReadHeaders cuando la acumulacion supera el
                    limite sin encontrar el delimitador.
                 2) THixRequest:Read traduce NIL+lHeadersOverflow a
                    HIX_REQ_ERR_HEADERS_TOOLARGE (6).
                 3) worker_http emite 431 Request Header Fields Too
                    Large en lugar de cerrar silenciosamente.

  Usage      : ./app.exe --cli Audit/D14
 -----------------------------------------------------------*/
#include "hbclass.ch"
#include "hbsocket.ch"
#include "hix_const.ch"
#include "hix_logger.ch"


FUNCTION HIX_TestAuditD14_Run()

   LOCAL hCtx := { "total" => 0, "passed" => 0, "failed" => 0, "results" => {} }

   HIX_MetricsInit()

   TRY
      _SafeD14( hCtx, "D14.flag.default.false",             {|| _D14_FlagDefault(       hCtx ) } )
      _SafeD14( hCtx, "D14.pending.overflow.sets.flag",     {|| _D14_PendingOverflow(   hCtx ) } )
      _SafeD14( hCtx, "D14.request.read.sets.errcode",      {|| _D14_RequestErrorCode(  hCtx ) } )
      _SafeD14( hCtx, "D14.normal.read.leaves.flag.off",    {|| _D14_NormalReadFlagOff( hCtx ) } )
   FINALLY
   END

   HIX_MetricsClose()

RETURN hCtx


STATIC PROCEDURE _SafeD14( hCtx, cTag, bTest )

   LOCAL oError

   TRY
      Eval( bTest )
   CATCH oError
      HixTU_Check( hCtx, .F., cTag + " threw: " + oError:description, "no throw", oError:description )
   END

RETURN


STATIC FUNCTION _CRLF() ; RETURN Chr( 13 ) + Chr( 10 )


// --------------------------------------------------------------------
// D14.flag.default.false — un THixIO recien creado no debe tener la
// flag puesta.
// --------------------------------------------------------------------
STATIC PROCEDURE _D14_FlagDefault( hCtx )

   LOCAL oIO := THixIO():New( NIL )

   HixTU_Check( hCtx, oIO:lHeadersOverflow == .F., ;
      "D14: THixIO:lHeadersOverflow arranca en .F.", ;
      ".F.", ;
      iif( oIO:lHeadersOverflow, ".T.", ".F." ) )

RETURN


// --------------------------------------------------------------------
// D14.pending.overflow.sets.flag — meter >8192 bytes sin CRLFCRLF en
// cPending y llamar ReadHeaders. Debe devolver NIL y marcar overflow
// sin siquiera tocar el socket (shortcut del fix).
// --------------------------------------------------------------------
STATIC PROCEDURE _D14_PendingOverflow( hCtx )

   LOCAL oIO := THixIO():New( NIL )
   LOCAL cRaw

   // 9000 bytes sin CRLFCRLF -> overflow directo via cPending (no
   // depende del socket, por eso podemos pasar NIL arriba sin crash).
   oIO:cPending := Replicate( "A", 9000 )

   cRaw := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cRaw == NIL, ;
      "D14: ReadHeaders con pending > MAX devuelve NIL", ;
      "NIL", ;
      iif( cRaw == NIL, "NIL", "len=" + hb_NToS( Len( cRaw ) ) ) )

   HixTU_Check( hCtx, oIO:lHeadersOverflow, ;
      "D14: ReadHeaders marca lHeadersOverflow al rebasar limite", ;
      ".T.", ;
      iif( oIO:lHeadersOverflow, ".T.", ".F." ) )

RETURN


// --------------------------------------------------------------------
// D14.request.read.sets.errcode — THixRequest:Read sobre la IO con
// overflow debe devolver .F. y nReadError = HIX_REQ_ERR_HEADERS_TOOLARGE.
// Es la senal que worker_http observa para emitir 431.
// --------------------------------------------------------------------
STATIC PROCEDURE _D14_RequestErrorCode( hCtx )

   LOCAL oIO := THixIO():New( NIL )
   LOCAL oReq, lRead

   oIO:cPending := Replicate( "A", 9000 )

   oReq  := THixRequest():New( oIO, "127.0.0.1", .F. )
   lRead := oReq:Read()

   HixTU_Check( hCtx, ! lRead, ;
      "D14: THixRequest:Read devuelve .F. ante header-flood", ;
      ".F.", ;
      iif( lRead, ".T.", ".F." ) )

   HixTU_Check( hCtx, oReq:nReadError == HIX_REQ_ERR_HEADERS_TOOLARGE, ;
      "D14: nReadError = HIX_REQ_ERR_HEADERS_TOOLARGE (6) ante header-flood", ;
      "6", ;
      hb_NToS( oReq:nReadError ) )

RETURN


// --------------------------------------------------------------------
// D14.normal.read.leaves.flag.off — regresion: un request OK no debe
// disparar la flag. El reset ocurre al entrar en ReadHeaders.
// --------------------------------------------------------------------
STATIC PROCEDURE _D14_NormalReadFlagOff( hCtx )

   LOCAL oIO := THixIO():New( NIL )
   LOCAL cRaw

   // Un request minimo con CRLFCRLF en el pending — ni siquiera toca
   // el socket (shortcut inmediato tras consumir cPending).
   oIO:cPending := "GET / HTTP/1.1" + _CRLF() + _CRLF()

   cRaw := oIO:ReadHeaders( 100 )

   HixTU_Check( hCtx, cRaw != NIL, ;
      "D14: ReadHeaders con request valido devuelve bytes", ;
      "not NIL", ;
      iif( cRaw == NIL, "NIL", "len=" + hb_NToS( Len( cRaw ) ) ) )

   HixTU_Check( hCtx, ! oIO:lHeadersOverflow, ;
      "D14: lHeadersOverflow queda en .F. tras request valido", ;
      ".F.", ;
      iif( oIO:lHeadersOverflow, ".T.", ".F." ) )

RETURN
