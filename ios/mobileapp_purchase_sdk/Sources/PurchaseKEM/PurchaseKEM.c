#include "include/PurchaseKEM.h"
#include <stdlib.h>
#define MLK_CONFIG_PARAMETER_SET 768
#define MLK_CONFIG_NAMESPACE_PREFIX wb_purchase_mlkem
#define MLK_CONFIG_INTERNAL_API_QUALIFIER static
#define MLK_CONFIG_EXTERNAL_API_QUALIFIER static
// Only the deterministic APIs are used. Entropy comes from SecureRandom/SecRandomCopyBytes.
static void randombytes(uint8_t *p, size_t n) { (void)p; (void)n; abort(); }
#include "mlkem/mlkem_native.c"

static void wipe(void *p, size_t n) {
    volatile uint8_t *v = p;
    while (n--) *v++ = 0;
}
int wb_purchase_enc(const uint8_t *seed, const uint8_t *coins, uint8_t *ct, uint8_t *ss) {
    uint8_t pk[1184], sk[2400];
    int rc = wb_purchase_mlkem_keypair_derand(pk, sk, seed);
    wipe(sk, sizeof sk);
    return rc ? rc : wb_purchase_mlkem_enc_derand(ct, ss, pk, coins);
}
int wb_purchase_dec(const uint8_t *seed, const uint8_t *ct, uint8_t *ss) {
    uint8_t pk[1184], sk[2400];
    int rc = wb_purchase_mlkem_keypair_derand(pk, sk, seed);
    if (!rc) rc = wb_purchase_mlkem_dec(ss, ct, sk);
    wipe(sk, sizeof sk);
    return rc;
}
