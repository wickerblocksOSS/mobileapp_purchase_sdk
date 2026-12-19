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

#ifdef WB_JNI
#include <jni.h>
JNIEXPORT jboolean JNICALL
Java_dev_storepurchases_android_PurchaseKEM_exchange(JNIEnv *env, jobject self,
        jbyteArray seed, jbyteArray coins, jbyteArray ciphertext, jbyteArray secret) {
    uint8_t s[64], r[32], ct[1088], ss[32];
    int rc = -1;
    (void)self;
    if (!seed || !ciphertext || !secret || (*env)->GetArrayLength(env,seed)!=64 ||
        (coins && (*env)->GetArrayLength(env,coins)!=32) ||
        (*env)->GetArrayLength(env,ciphertext)!=1088 || (*env)->GetArrayLength(env,secret)!=32)
        return JNI_FALSE;
    (*env)->GetByteArrayRegion(env,seed,0,64,(jbyte*)s);
    if ((*env)->ExceptionCheck(env)) goto done;
    if (coins) {
        (*env)->GetByteArrayRegion(env,coins,0,32,(jbyte*)r);
        if ((*env)->ExceptionCheck(env)) goto done;
        rc = wb_purchase_enc(s,r,ct,ss);
        if (!rc) (*env)->SetByteArrayRegion(env,ciphertext,0,1088,(jbyte*)ct);
    } else {
        (*env)->GetByteArrayRegion(env,ciphertext,0,1088,(jbyte*)ct);
        if ((*env)->ExceptionCheck(env)) goto done;
        rc = wb_purchase_dec(s,ct,ss);
    }
    if (!rc && !(*env)->ExceptionCheck(env))
        (*env)->SetByteArrayRegion(env,secret,0,32,(jbyte*)ss);
done:
    wipe(s,sizeof s); wipe(r,sizeof r); wipe(ss,sizeof ss);
    return rc == 0 ? JNI_TRUE : JNI_FALSE;
}
#endif
