#ifndef WB_PURCHASE_KEM_H
#define WB_PURCHASE_KEM_H
#include <stdint.h>
// seed: 64 random bytes, coins: fresh 32 random bytes, ciphertext: 1088 bytes, shared: 32 bytes.
int wb_purchase_enc(const uint8_t *seed, const uint8_t *coins, uint8_t *ciphertext, uint8_t *shared);
int wb_purchase_dec(const uint8_t *seed, const uint8_t *ciphertext, uint8_t *shared);
#endif
