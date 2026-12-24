/*-----------------------------------------------------------
  File ......: hix_flash.prg
  Author.....: Carles Aubia Floresvi (Charly 9000)
  Created....: 2026-05-26
  Description: Flash messages for form validation (per-tab, session-based).
  License....: This Source Code Form is subject to the terms of the
               Mozilla Public License, v. 2.0. (https://mozilla.org/MPL/2.0/).
               Copyright (c) 2026 Carles Aubia Floresví - HIX Server Project
 -----------------------------------------------------------*/

// ---------------------------------------------------------- //
// HELPER
FUNCTION UFlash( cFormId )
RETURN TFlash():New( cFormId )

#INCLUDE "hbclass.ch"

#DEFINE FLASH_SESSION_KEY  "_flash"

CLASS TFlash

   HIDDEN:
   DATA oSess
   DATA cFormId
   DATA hBag        // bag del formId (referencia compartida en la sesión)
   DATA lDirty      // indica si hay cambios pendientes de guardar

   METHOD _Sync( lWrite )  // mantiene ::hBag enlazado con la sesión

   EXPORTED:
   METHOD New( cFormId )
   METHOD Destroy()       // destructor automático

   METHOD GetId()
   METHOD Set( cKey, xVal )
   METHOD Get( cKey, xDefault )
   METHOD Has( cKey )
   METHOD Delete( cKey )
   METHOD Clear()
   METHOD Save()          // flush explícito a sesión

ENDCLASS

// ------------------------------------------------------------
// CONSTRUCTOR — carga el bag UNA sola vez
// ------------------------------------------------------------

METHOD New( cFormId ) CLASS TFlash

   LOCAL hFlash, cEntropy

   ::oSess   := USession()
   ::lDirty  := .F.
   // [H13] Entropía del formId: OS CSPRNG (HIX_EntropyChunk → RAND_bytes).
   // [A-09] Sin CSPRNG en prod HIX_EntropyChunk devuelve NIL. Caemos a
   // un formId determinista basado solo en timestamp — colisionable pero
   // marcado para que el caller detecte el degradado si lo audita.
   IF ! Empty( cFormId )
      ::cFormId := cFormId
   ELSE
      cEntropy := HIX_EntropyChunk()
      IF cEntropy == NIL
         ::cFormId := "noent-" + hb_NToS( Int( hb_TToSec( hb_DateTime() ) ) ) + ;
                      "-" + hb_NToS( hb_MilliSeconds() )
      ELSE
         ::cFormId := hb_MD5( hb_ntos( Int( hb_TToSec( hb_DateTime() ) ) ) + cEntropy )
      ENDIF
   ENDIF

   // Carga el bag completo de _flash una sola vez
   hFlash := ::oSess:Get( FLASH_SESSION_KEY )

   IF ValType( hFlash ) != "H"

      hFlash := { => }

   ENDIF

   // Si el bag del formId ya existe en la sesión se comparte por
   // referencia; si no, se crea local y _Sync() lo enlazará en la
   // primera escritura. Así, varias instancias UFlash() con el mismo
   // formId trabajan siempre sobre el mismo bag y no se pisan los
   // mensajes al Save().
   // Requiere que la sesión se establezca una única vez por petición.

   IF hb_HHasKey( hFlash, ::cFormId )

      ::hBag := hFlash[ ::cFormId ]
   ELSE
      ::hBag := { => }

   ENDIF

   HB_HCaseMatch( ::hBag, .F. )

RETURN Self

// ------------------------------------------------------------
// _Sync( lWrite ) — mantiene ::hBag enlazado por referencia con el
// bag del formId en el estado de sesión de la petición:
//   · Si el bag existe y es OTRO objeto (p.ej. un Save lo eliminó
//     por vacío y otra instancia lo volvió a crear), fusiona las
//     escrituras propias y reconecta. Un bag desconectado solo
//     puede contener claves escritas por esta instancia, así que
//     la fusión nunca resucita mensajes consumidos.
//   · Si no existe, lo (re)enlaza cuando hay algo que compartir
//     (lWrite .T. o contenido propio). En lecturas sin contenido
//     no crea nada, para no dejar bags vacíos en la sesión.
// ------------------------------------------------------------
METHOD _Sync( lWrite ) CLASS TFlash

   LOCAL hFlash := ::oSess:Get( FLASH_SESSION_KEY )

   __defaultNIL( @lWrite, .F. )

   IF ValType( hFlash ) != "H"

      hFlash := { => }

   ENDIF

   IF hb_HHasKey( hFlash, ::cFormId )

      IF !( hFlash[ ::cFormId ] == ::hBag )

         hb_HMerge( hFlash[ ::cFormId ], ::hBag )   // preserva escrituras propias
         ::hBag := hFlash[ ::cFormId ]
         ::oSess:Set( FLASH_SESSION_KEY, hFlash )

      ENDIF

   ELSEIF lWrite .OR. ! Empty( ::hBag )

      hFlash[ ::cFormId ] := ::hBag
      ::oSess:Set( FLASH_SESSION_KEY, hFlash )

   ENDIF

RETURN Self

// ------------------------------------------------------------
// PÚBLICOS
// ------------------------------------------------------------

METHOD GetId() CLASS TFlash
RETURN ::cFormId

// Set( key, val ) — acumula sin guardar
// Set( hash )     — merge de todos los pares + auto-Save()
METHOD Set( cKey, xVal ) CLASS TFlash

   ::_Sync( .T. )

   IF ValType( cKey ) == "H"

      hb_HMerge( ::hBag, cKey )
      ::lDirty := .T.
      ::Save()
   ELSE
      ::hBag[ cKey ] := xVal
      ::lDirty       := .T.

   ENDIF

RETURN Self

METHOD Get( cKey, xDefault ) CLASS TFlash

   LOCAL xVal

   __defaultNIL( @xDefault, "" )

   ::_Sync( .F. )

   IF hb_HHasKey( ::hBag, cKey )

      xVal := ::hBag[ cKey ]
      hb_HDel( ::hBag, cKey )
      ::lDirty := .T.

   ENDIF


   IF Empty( xVal )

      xVal := xDefault

   ENDIF

RETURN xVal

METHOD Has( cKey ) CLASS TFlash

   ::_Sync( .F. )

RETURN hb_HHasKey( ::hBag, cKey ) .AND. ! Empty( ::hBag[ cKey ] )

METHOD Delete( cKey ) CLASS TFlash

   ::_Sync( .F. )

   IF hb_HHasKey( ::hBag, cKey )

      hb_HDel( ::hBag, cKey )
      ::lDirty := .T.

   ENDIF

RETURN Self

METHOD Clear() CLASS TFlash

   ::_Sync( .F. )
   hb_HClear( ::hBag )   // vacía in situ: mantiene la referencia compartida
   ::lDirty := .T.

RETURN Self

// Flush a sesión — llamar UNA vez al final
METHOD Save() CLASS TFlash

   LOCAL hFlash

   IF ! ::lDirty

      RETURN Self   // nada cambió, no tocamos la sesión

   ENDIF

   ::_Sync( .T. )

   hFlash := ::oSess:Get( FLASH_SESSION_KEY )

   IF ValType( hFlash ) != "H"

      hFlash := { => }

   ENDIF

   IF Empty( ::hBag )

      // Bag vacío → eliminar el formId de _flash

      IF hb_HHasKey( hFlash, ::cFormId )

         hb_HDel( hFlash, ::cFormId )

      ENDIF

   ELSE
      hFlash[ ::cFormId ] := ::hBag

   ENDIF

   ::oSess:Set( FLASH_SESSION_KEY, hFlash )
   ::oSess:Save()

   ::lDirty := .F.

RETURN Self

METHOD Destroy() CLASS TFlash

   IF ::lDirty

      ::Save()

   ENDIF

RETURN Self
