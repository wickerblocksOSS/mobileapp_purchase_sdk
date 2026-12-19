package dev.storepurchases.android

import android.app.Activity

/** Internal only. Host authority must bind the authenticated context, session, native account,
 * customer authorization and replacement token to verified backend data. No public wiring. */
internal class PlaySubscriptionCheckout(private val manager:PlayBillingManager,private val storage:SQLiteStorage,
    private val scope:PlaySubscriptionScope,private val main:((()->Unit)->Unit),private val now:()->Long,
    private val authorized:(String,PlaySelection,PlayReplacement?)->Boolean,context:android.content.Context,
    private val offerAuthorization:((String,String,PlaySelection)->PlayOfferAuthorization?)?=null,private val verifyOffer:((PlayOfferAuthorization)->Boolean)?=null) {
    init { if(context.applicationContext.packageName!=scope.app) throw StorageException(StorageFault.constraint) }
    private fun permits(session:String,operation:String,selection:PlaySelection,replacement:PlayReplacement?):Boolean {
        if(selection.request.offerId!=null && !runCatching { PlayOfferEligibility.permits(scope,session,operation,selection,now(),offerAuthorization?.invoke(session,operation,selection),verifyOffer) }.getOrDefault(false)) return false
        if(scope.account.length !in 1..64 || !scope.account.matches(Regex("[A-Za-z0-9_-]+")) ||
            selection.request.kind !in playSubscriptionKinds || !manager.verificationKey.available) return false
        if(replacement==null) return authorized(session,selection,null)
        return replacement.token.length in 1..16384 && replacement.token.isNotBlank() &&
            LedgerIdentity.digest("google",scope.app,scope.environment,replacement.token)==replacement.origin.identityDigest &&
            PlaySubscriptionPlan.permits(scope.context,replacement.origin,selection,replacement.mode,replacement.allowedModes,now(),replacement.maxAge){authorized(session,selection,replacement)}
    }
    private fun fingerprint(s:PlaySelection,r:PlayReplacement?):String {
        val original=listOf("google-subscription-v1",s.request.sku,s.request.option,s.request.offerId ?: "",s.offer.token!!,s.product.title,s.product.description)+
            s.offer.phases.flatMap { listOf(it.formatted,it.currency,it.micros.toString(),it.period,it.recurrence.toString(),it.cycles.toString()) }+
            listOf(r?.origin?.identityDigest ?: "",r?.origin?.sku ?: "",r?.origin?.basePlan ?: "",r?.mode?.name ?: "")
        val fields=if(s.request.kind=="autoRenewing" && (r==null || r.origin.kind=="autoRenewing")) original else original+listOf("plan-v2",s.request.kind,s.offer.commitmentPayments?.toString() ?: "",s.offer.subsequentCommitmentPayments?.toString() ?: "",r?.origin?.kind ?: "")
        return ProtectedEvidence.sha256(fields.joinToString(""){ "${it.toByteArray(Charsets.UTF_8).size}:$it" }.toByteArray(Charsets.UTF_8))
    }
    fun launch(session:String,selectionId:String,operation:String,deadline:Long,replacement:PlayReplacement?,host:()->Activity?,done:(Result<PlayLaunch>)->Unit) {
        val selection=manager.selection(session,selectionId)
        if(selection==null || !permits(session,operation,selection,replacement) || host()==null) {done(Result.failure(StorageException(StorageFault.constraint)));return}
        val fingerprint=fingerprint(selection,replacement)
        storage.perform({db ->
            val ctx=db.rows("SELECT app_id,provider,environment,subject_ref FROM contexts WHERE id=?",arrayOf(scope.context),1).singleOrNull()
            if(ctx!=listOf(scope.app,"google",scope.environment,scope.subject)) throw StorageException(StorageFault.constraint)
            val target=db.rows("SELECT d.id FROM store_products s JOIN product_definitions d ON d.id=s.definition_id AND d.context_id=s.context_id AND d.config_id=s.config_id JOIN config_revisions f ON f.id=s.config_id AND f.context_id=s.context_id JOIN contexts c ON c.id=s.context_id AND c.config_hash=f.hash WHERE s.context_id=? AND s.config_id=? AND s.provider='google' AND s.sku=? AND s.base_plan=? AND s.purchase_option='' AND d.kind=?",arrayOf(scope.context,scope.config,selection.request.sku,selection.request.option,selection.request.kind),2).singleOrNull()?.get(0) ?: throw StorageException(StorageFault.constraint)
            if(replacement!=null) {
                val old=db.rows("SELECT t.id FROM transactions t JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id WHERE t.context_id=? AND t.store_identity_digest=? AND t.provider='google' AND t.purchase_state='purchased' AND t.verification_state IN ('locallyVerified','serverVerified') AND i.verified_kind=? AND s.sku=? AND s.base_plan=?",arrayOf(scope.context,replacement.origin.identityDigest,replacement.origin.kind,replacement.origin.sku,replacement.origin.basePlan),2)
                if(old.size!=1) throw StorageException(StorageFault.constraint)
            }
            val journal=CheckoutJournal(db);val ticket=journal.prepare(scope.context,operation,target,scope.config,fingerprint,now(),deadline)
            if(ticket.state!="prepared") ticket to false else journal.markMayHaveSubmitted(journal.authorize(ticket,now(),fingerprint,true),now(),true,fingerprint) to true
        }){ result -> main {
            val pair=result.getOrElse{done(Result.failure(it));return@main}
            val ticket=pair.first
            if(!pair.second) done(Result.success(PlayLaunch(ticket,null)))
            else manager.launchSubscriptionSelected(session,selectionId,selection,scope.account,replacement,{
                if(now()<ticket.deadline && permits(session,operation,selection,replacement)) host() else null
            }){code ->
                // No callback proves ownership or changes a predecessor. Pending/recovery stays unresolved.
                if(code==0) done(Result.success(PlayLaunch(ticket,code)))
                else storage.perform({db->CheckoutJournal(db).observe(ticket,now(),CheckoutOutcome.uncertain)}){changed->main{done(changed.map{PlayLaunch(it,code)})}}
            }
        }}
    }
}
