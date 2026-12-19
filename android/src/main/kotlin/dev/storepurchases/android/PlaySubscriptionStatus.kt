package dev.storepurchases.android

/** The supplied verifier must validate the complete status (including account, environment,
 * linked token and all dates) against authenticated backend evidence. No Dart access. */
internal data class PlayServerSubscription(val fact:SubscriptionFact,val identityDigest:String,val sku:String,val basePlan:String,val linkedIdentityDigest:String?,val kind:String="autoRenewing",val purchasedAt:Long?=null,val planDurationMs:Long?=null,val authoritativeDeadline:Long?=null,val commitment:PlayCommitment?=null)
internal class PlaySubscriptionStatus(private val db:SQLiteStorage,private val verify:(PlayServerSubscription)->Boolean,private val revalidate:(GrantOrigin)->Boolean,private val verifyHistorical:(SubscriptionFact)->Boolean = { false }) {
    /** Deadline only from the same trusted server-verifier boundary; never from a local receipt. */
    fun acknowledgementDeadline(status:PlayServerSubscription):Long? {
        if(status.fact.authority!="serverVerified" || !verify(status) || !PlaySubscriptionTerms.valid(status.kind,status.fact.status,status.fact.autoRenew,status.commitment)) return null
        return PlaySubscriptionTerms.acknowledgementDeadline(status.kind,status.fact.status in setOf("active","cancelled","grace","billingRetry","accountHold","paused"),status.purchasedAt,status.planDurationMs,status.authoritativeDeadline)
    }
    private fun persistTerms(status:PlayServerSubscription,existing:Boolean) {
        val f=status.fact
        val commitment=status.commitment
        val deadline=acknowledgementDeadline(status)
        val values=listOf(status.kind,status.purchasedAt?.toString(),status.planDurationMs?.toString(),deadline?.toString(),commitment?.initialPayments?.toString(),commitment?.subsequentPayments?.toString(),commitment?.remainingPayments?.toString(),commitment?.cancellationScheduled?.let{if(it) "1" else "0"})
        val key=arrayOf(f.context,f.item,f.version.toString())
        val saved=db.rows("SELECT kind,purchased_at,plan_duration_ms,acknowledgement_deadline,initial_commitment,subsequent_commitment,remaining_commitment,cancellation_scheduled FROM play_subscription_terms WHERE context_id=? AND item_id=? AND source_version=?",key,1).singleOrNull()
        if(saved!=null) { if(saved!=values) throw StorageException(StorageFault.constraint);return }
        // An authenticated replay of a pre-v6 observation may fill the previously absent terms.
        // No lifecycle revision is changed for that historical backfill.
        if(existing && !verify(status)) throw StorageException(StorageFault.constraint)
        db.execute("INSERT INTO play_subscription_terms(context_id,item_id,source_version,kind,purchased_at,plan_duration_ms,acknowledgement_deadline,initial_commitment,subsequent_commitment,remaining_commitment,cancellation_scheduled) VALUES(?,?,?,?,?,?,?,?,?,?,?)",(key.toList()+values).toTypedArray())
    }
    /** Reopen only authenticated observations for the active subject and catalog.
     * No renewal, extension or negative inference from an absent store response. */
    fun recover(context:String,subject:String,config:String,items:Set<String>,
                policy:GrantPolicy,time:GrantTime):Map<String,GrantValue> {
        if(!time.trusted || time.now<0 || policy.maxAgeMs<=0 || items.size !in 1..128)
            throw StorageException(StorageFault.constraint)
        val result=mutableMapOf<String,GrantValue>()
        db.transaction {
            val allowed=db.rows("""SELECT c.id FROM contexts c
                JOIN config_revisions f ON f.context_id=c.id AND f.hash=c.config_hash
                WHERE c.id=? AND c.subject_ref=? AND c.provider='google' AND f.id=?
                AND COALESCE((SELECT trusted_at FROM entitlement_clock WHERE context_id=c.id),0)<=?+0""",
                arrayOf(context,subject,config,time.now.toString()),1)
            if(allowed.size!=1) throw StorageException(StorageFault.constraint)
            val repository=SubscriptionRepository(db,{ f ->
                f.authority=="serverVerified" && verifyHistorical(f) &&
                    db.rows("""SELECT 1 FROM play_subscription_terms p
                        JOIN transaction_items i ON i.context_id=p.context_id AND i.id=p.item_id AND i.verified_kind=p.kind
                        JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
                        JOIN store_products s ON s.context_id=i.context_id AND s.id=i.store_product_id
                        WHERE p.context_id=? AND p.item_id=? AND p.source_version=? AND s.config_id=?
                        AND t.provider='google' AND t.verification_state IN ('locallyVerified','serverVerified')
                        AND (t.purchase_state='purchased' OR (?='revoked' AND t.purchase_state IN ('revoked','refunded')))
                        AND NOT EXISTS(SELECT 1 FROM adjustment_watermarks w WHERE w.context_id=i.context_id AND w.item_id=i.id AND w.refunded_quantity>0)""",
                        arrayOf(context,f.item,f.version.toString(),config,f.status),1).size==1
            })
            for(item in items) result[item]=repository.project(context,item,policy,time)
        }
        return result
    }

    fun record(status:PlayServerSubscription,policy:GrantPolicy,time:GrantTime) {
        val f=status.fact
        fun digest(s:String)=s.matches(Regex("[0-9a-f]{64}"))
        fun matches():Boolean {
            if(f.authority!="serverVerified" || !digest(status.identityDigest) || status.sku.isBlank() || status.basePlan.isBlank() || status.kind !in playSubscriptionKinds || (status.kind=="prepaid" && f.graceUntil!=null) || !PlaySubscriptionTerms.valid(status.kind,f.status,f.autoRenew,status.commitment) || !verify(status)) return false
            val row=db.rows("SELECT t.store_identity_digest,s.sku,s.base_plan,i.verified_kind,t.provider FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id WHERE i.id=? AND i.context_id=?",arrayOf(f.item,f.context),1).singleOrNull()
            if(row!=listOf(status.identityDigest,status.sku,status.basePlan,status.kind,"google")) return false
            if((status.linkedIdentityDigest==null)!=(f.predecessor==null)) return false
            // Pending replacement is a checkout observation, not an effective successor.
            if(f.predecessor!=null && f.status in setOf("pending","unknown")) return false
            if(f.predecessor!=null) {
                val linked=status.linkedIdentityDigest ?: return false
                if(!digest(linked) || linked==status.identityDigest) return false
                val prior=db.rows("SELECT t.store_identity_digest,t.provider,i.verified_kind FROM transaction_items i JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id WHERE i.id=? AND i.context_id=?",arrayOf(f.predecessor,f.context),1).singleOrNull()
                if(prior==null || prior[0]!=linked || prior[1]!="google" || prior[2] !in playSubscriptionKinds) return false
            }
            return true
        }
        if(!matches() || (status.purchasedAt!=null && (status.purchasedAt<0 || status.purchasedAt>f.verifiedAt)) || (status.planDurationMs!=null && status.planDurationMs<=0) || (status.authoritativeDeadline!=null && (status.purchasedAt==null || status.authoritativeDeadline<=status.purchasedAt))) throw StorageException(StorageFault.constraint)
        // The existing engine owns revision, deduplication, projection and outbox atomicity.
        // Only this specific verified observation is accepted; other facts require their own verifier.
        EntitlementEngine(db,verifySubscription={ if(it==f) matches() else verifyHistorical(it) },revalidate=revalidate).recordSubscription(f,policy,time){existing -> persistTerms(status,existing)}
    }
}
