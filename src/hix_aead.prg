/*-----------------------------------------------------------
  File ......: hix_aead.prg
  Author.....: Charly 9000
  Created....: 2026-12-12
  Version....: 1.0.0
  Description: AEAD (AES-256-GCM) bridge para HIX. Sustituye el
               cifrado Blowfish de sesiones por autenticado
               moderno. Convive con el camino legacy: hix_session
               elige el camino preferido según disponibilidad y
               deja caminos de lectura para el formato anterior.
  Usage      : HIX_AeadAvailable() -> .T./.F.
               HIX_AeadSeal( cKey32, cPlain ) -> cBlob | NIL
               HIX_AeadOpen( cKey32, cBlob )  -> cPlain | NIL
  Notes      : libcrypto se resuelve en runtime (mismo .so/.dll
               que hix_password.prg). Si no está, HIX_AeadSeal
               devuelve NIL y el llamador cae a su legacy.
               Formato del blob: IV(12) + CT + TAG(16).
               Key: 32 bytes exactos (derivar con hb_SHA256 del
               seed y hb_hexToStr para que sea binario).
 -----------------------------------------------------------*/

FUNCTION HIX_AeadAvailable()
RETURN _HIX_AEADREADY()


FUNCTION HIX_AeadSeal( cKey, cPlain )

   IF ! HB_ISSTRING( cKey ) .OR. Len( cKey ) != 32
      RETURN NIL
   ENDIF
   IF ! HB_ISSTRING( cPlain )
      RETURN NIL
   ENDIF

RETURN _HIX_AEADSEAL( cKey, cPlain )


FUNCTION HIX_AeadOpen( cKey, cBlob )

   IF ! HB_ISSTRING( cKey ) .OR. Len( cKey ) != 32
      RETURN NIL
   ENDIF
   IF ! HB_ISSTRING( cBlob ) .OR. Len( cBlob ) < 28  // 12 iv + 0 ct + 16 tag
      RETURN NIL
   ENDIF

RETURN _HIX_AEADOPEN( cKey, cBlob )


// HIX_AeadKeyFromSeed — derive a 32-byte AES-256 key from an
// arbitrary seed. Deterministic (same seed → same key) so
// existing sessions remain openable across restarts.
FUNCTION HIX_AeadKeyFromSeed( cSeed )

   LOCAL cHex

   IF ! HB_ISSTRING( cSeed ) .OR. Empty( cSeed )
      RETURN NIL
   ENDIF

   cHex := hb_SHA256( cSeed )   // 64 hex chars = 32 bytes
   IF Len( cHex ) != 64
      RETURN NIL
   ENDIF

RETURN hb_hexToStr( cHex )


#pragma BEGINDUMP
#include "hbapi.h"

#if defined( _WIN32 ) || defined( _WIN64 )
   #include <windows.h>
   typedef HMODULE hix_aead_lib;
   #define HIX_AEAD_OPEN( name )      LoadLibraryA( name )
   #define HIX_AEAD_SYM( lib, name )  ( void * ) GetProcAddress( lib, name )
   static const char * s_aead_names[] = { "libcrypto-4-x64.dll", "libcrypto-3-x64.dll", "libcrypto.dll", 0 };
#else
   #include <dlfcn.h>
   typedef void * hix_aead_lib;
   #define HIX_AEAD_OPEN( name )      dlopen( name, RTLD_NOW | RTLD_LOCAL )
   #define HIX_AEAD_SYM( lib, name )  dlsym( lib, name )
   static const char * s_aead_names[] = { "libcrypto.so.4", "libcrypto.so.3", "libcrypto.so.1.1", "libcrypto.so", 0 };
#endif

/* EVP opaque types */
typedef void   evp_cipher_ctx;
typedef void   evp_cipher;

typedef evp_cipher_ctx * ( * ae_ctx_new_fn   )( void );
typedef void             ( * ae_ctx_free_fn  )( evp_cipher_ctx * );
typedef int              ( * ae_enc_init_fn  )( evp_cipher_ctx *, const evp_cipher *, void *, const unsigned char *, const unsigned char * );
typedef int              ( * ae_enc_upd_fn   )( evp_cipher_ctx *, unsigned char *, int *, const unsigned char *, int );
typedef int              ( * ae_enc_fin_fn   )( evp_cipher_ctx *, unsigned char *, int * );
typedef int              ( * ae_ctrl_fn      )( evp_cipher_ctx *, int, int, void * );
typedef const evp_cipher * ( * ae_cipher_fn  )( void );
typedef int              ( * ae_rand_fn      )( unsigned char *, int );

/* EVP_CIPHER_CTX_ctrl types */
#define EVP_CTRL_GCM_GET_TAG   0x10
#define EVP_CTRL_GCM_SET_TAG   0x11
#define AEAD_IV_LEN            12
#define AEAD_TAG_LEN           16

static hix_aead_lib    s_aead_lib    = ( hix_aead_lib ) 0;
static ae_ctx_new_fn   s_ctx_new     = 0;
static ae_ctx_free_fn  s_ctx_free    = 0;
static ae_enc_init_fn  s_enc_init    = 0;
static ae_enc_upd_fn   s_enc_update  = 0;
static ae_enc_fin_fn   s_enc_final   = 0;
static ae_enc_init_fn  s_dec_init    = 0;
static ae_enc_upd_fn   s_dec_update  = 0;
static ae_enc_fin_fn   s_dec_final   = 0;
static ae_ctrl_fn      s_ctx_ctrl    = 0;
static ae_cipher_fn    s_aes256gcm   = 0;
static ae_rand_fn      s_rand_bytes  = 0;

static int hix_aead_ready( void )
{
   int i;
   if( s_enc_init && s_dec_init && s_aes256gcm && s_rand_bytes )
      return 1;
   if( ! s_aead_lib )
      for( i = 0; s_aead_names[ i ]; i++ )
         if( ( s_aead_lib = HIX_AEAD_OPEN( s_aead_names[ i ] ) ) != ( hix_aead_lib ) 0 )
            break;
   if( ! s_aead_lib )
      return 0;
   s_ctx_new    = ( ae_ctx_new_fn   ) HIX_AEAD_SYM( s_aead_lib, "EVP_CIPHER_CTX_new" );
   s_ctx_free   = ( ae_ctx_free_fn  ) HIX_AEAD_SYM( s_aead_lib, "EVP_CIPHER_CTX_free" );
   s_enc_init   = ( ae_enc_init_fn  ) HIX_AEAD_SYM( s_aead_lib, "EVP_EncryptInit_ex" );
   s_enc_update = ( ae_enc_upd_fn   ) HIX_AEAD_SYM( s_aead_lib, "EVP_EncryptUpdate" );
   s_enc_final  = ( ae_enc_fin_fn   ) HIX_AEAD_SYM( s_aead_lib, "EVP_EncryptFinal_ex" );
   s_dec_init   = ( ae_enc_init_fn  ) HIX_AEAD_SYM( s_aead_lib, "EVP_DecryptInit_ex" );
   s_dec_update = ( ae_enc_upd_fn   ) HIX_AEAD_SYM( s_aead_lib, "EVP_DecryptUpdate" );
   s_dec_final  = ( ae_enc_fin_fn   ) HIX_AEAD_SYM( s_aead_lib, "EVP_DecryptFinal_ex" );
   s_ctx_ctrl   = ( ae_ctrl_fn      ) HIX_AEAD_SYM( s_aead_lib, "EVP_CIPHER_CTX_ctrl" );
   s_aes256gcm  = ( ae_cipher_fn    ) HIX_AEAD_SYM( s_aead_lib, "EVP_aes_256_gcm" );
   s_rand_bytes = ( ae_rand_fn      ) HIX_AEAD_SYM( s_aead_lib, "RAND_bytes" );

   return s_ctx_new && s_ctx_free && s_enc_init && s_enc_update && s_enc_final &&
          s_dec_init && s_dec_update && s_dec_final && s_ctx_ctrl && s_aes256gcm && s_rand_bytes;
}

static void hix_aead_cleanse( void * p, unsigned int n )
{
   volatile unsigned char * v = ( volatile unsigned char * ) p;
   while( n-- )
      *v++ = 0;
}

HB_FUNC( _HIX_AEADREADY )
{
   hb_retl( hix_aead_ready() ? HB_TRUE : HB_FALSE );
}

HB_FUNC( _HIX_AEADSEAL )
{
   const unsigned char * key;
   const unsigned char * plain;
   int                   plain_len;
   unsigned char       * buf;
   unsigned char         iv[ AEAD_IV_LEN ];
   unsigned char         tag[ AEAD_TAG_LEN ];
   evp_cipher_ctx      * ctx;
   int                   out_len = 0;
   int                   final_len = 0;

   if( ! HB_ISCHAR( 1 ) || ! HB_ISCHAR( 2 ) ||
       hb_parclen( 1 ) != 32 || ! hix_aead_ready() )
      return;

   key       = ( const unsigned char * ) hb_parc( 1 );
   plain     = ( const unsigned char * ) hb_parc( 2 );
   plain_len = ( int ) hb_parclen( 2 );

   if( s_rand_bytes( iv, AEAD_IV_LEN ) != 1 )
      return;

   ctx = s_ctx_new();
   if( ! ctx )
      return;

   buf = ( unsigned char * ) hb_xgrab( AEAD_IV_LEN + plain_len + AEAD_TAG_LEN );

   if( s_enc_init( ctx, s_aes256gcm(), 0, key, iv ) != 1 ) goto fail;
   if( plain_len > 0 && s_enc_update( ctx, buf + AEAD_IV_LEN, &out_len, plain, plain_len ) != 1 ) goto fail;
   if( s_enc_final( ctx, buf + AEAD_IV_LEN + out_len, &final_len ) != 1 ) goto fail;
   if( s_ctx_ctrl( ctx, EVP_CTRL_GCM_GET_TAG, AEAD_TAG_LEN, tag ) != 1 ) goto fail;

   /* Layout: iv(12) | ct(plain_len) | tag(16) */
   memcpy( buf, iv, AEAD_IV_LEN );
   memcpy( buf + AEAD_IV_LEN + plain_len, tag, AEAD_TAG_LEN );

   hb_retclen( ( const char * ) buf, AEAD_IV_LEN + plain_len + AEAD_TAG_LEN );
   hix_aead_cleanse( buf, AEAD_IV_LEN + plain_len + AEAD_TAG_LEN );
   hb_xfree( buf );
   s_ctx_free( ctx );
   return;

fail:
   hix_aead_cleanse( buf, AEAD_IV_LEN + plain_len + AEAD_TAG_LEN );
   hb_xfree( buf );
   s_ctx_free( ctx );
}

HB_FUNC( _HIX_AEADOPEN )
{
   const unsigned char * key;
   const unsigned char * blob;
   int                   blob_len;
   int                   ct_len;
   evp_cipher_ctx      * ctx;
   unsigned char       * out;
   int                   out_len = 0;
   int                   final_len = 0;

   if( ! HB_ISCHAR( 1 ) || ! HB_ISCHAR( 2 ) ||
       hb_parclen( 1 ) != 32 || hb_parclen( 2 ) < AEAD_IV_LEN + AEAD_TAG_LEN ||
       ! hix_aead_ready() )
      return;

   key      = ( const unsigned char * ) hb_parc( 1 );
   blob     = ( const unsigned char * ) hb_parc( 2 );
   blob_len = ( int ) hb_parclen( 2 );
   ct_len   = blob_len - AEAD_IV_LEN - AEAD_TAG_LEN;

   ctx = s_ctx_new();
   if( ! ctx )
      return;

   out = ( unsigned char * ) hb_xgrab( ct_len > 0 ? ct_len : 1 );

   if( s_dec_init( ctx, s_aes256gcm(), 0, key, blob /* iv */ ) != 1 ) goto bad;
   if( ct_len > 0 && s_dec_update( ctx, out, &out_len, blob + AEAD_IV_LEN, ct_len ) != 1 ) goto bad;
   if( s_ctx_ctrl( ctx, EVP_CTRL_GCM_SET_TAG, AEAD_TAG_LEN,
                   ( void * )( blob + AEAD_IV_LEN + ct_len ) ) != 1 ) goto bad;
   if( s_dec_final( ctx, out + out_len, &final_len ) != 1 ) goto bad;

   hb_retclen( ( const char * ) out, out_len + final_len );
   hix_aead_cleanse( out, ct_len > 0 ? ct_len : 1 );
   hb_xfree( out );
   s_ctx_free( ctx );
   return;

bad:
   hix_aead_cleanse( out, ct_len > 0 ? ct_len : 1 );
   hb_xfree( out );
   s_ctx_free( ctx );
}
#pragma ENDDUMP
