package dev.storepurchases.android

/** Internal foreground/native recovery seam. All methods entered on the manager main queue.
 * verify must validate the fresh signed receipt, persisted protected proof and exact account/quantity.
 * No absence-based consumption inference. No automatic retry of an uncertain dispatch. */
internal class PlayConsumableSettlement(private val manager:PlayBillingManager,private val storage:SQLiteStorage,
    private val main:((()->Unit)->Unit),private val now:()->Long,
    private val verify:(SQLiteStorage,SettlementOrigin,PlayReceipt)->Boolean) {
    fun consume(context:String,transaction:String,receipt:PlayReceipt,owner:String,deadline:Long,policy:SettlementPolicy,done:(Result<Boolean>)->Unit) {
        manager.acknowledgementSnapshot { snapshot ->
            val fresh=snapshot?.receipts?.singleOrNull{it.token==receipt.token}
            if(snapshot==null || fresh==null || fresh.state!=1) {done(Result.success(false));return@acknowledgementSnapshot}
            val at=now()
            storage.perform({db ->
                val scheduler=CompletionScheduler(db){o -> o.context==context && o.transaction==transaction && o.action=="consume" && verify(db,o,fresh)}
                val id=scheduler.request(context,transaction,"consume",at,deadline)
                val lease=scheduler.claim(context,id,owner,at,policy)
                if(lease!=null) scheduler.validateForDispatch(lease,now())
                lease
            }) { result -> main {
                if(result.isFailure) {done(Result.failure(result.exceptionOrNull()!!));return@main}
                val lease=result.getOrNull()
                if(lease==null){done(Result.success(false));return@main}
                manager.consume(snapshot,fresh,{now() in at until lease.until}) { code ->
                    storage.perform({db ->
                        CompletionScheduler(db){o -> o==lease.origin && verify(db,o,fresh)}.finish(lease,now(),if(code==0) SettlementOutcome.confirmed else SettlementOutcome.uncertain,policy)
                        code==0
                    }) { outcome -> main {done(outcome)} }
                }
            } }
        }
    }
    /** A trusted authoritative consumption record, not missing ownership, is required. */
    fun reconcile(context:String,job:String,at:Long,revalidate:(SettlementOrigin)->Boolean,confirmed:(SettlementOrigin)->Boolean,done:(Result<Unit>)->Unit) {
        storage.perform({db -> CompletionScheduler(db){it.action=="consume" && revalidate(it)}.reconcileCompleted(context,job,at,confirmed)}){result->main{done(result)}}
    }
}

/** Single dedicated Play SKU. The native host supplies the active account,
 * exact store mapping and a durable decision on historical credit eligibility. */
internal class PlayUnitAcquisition(private val db:SQLiteStorage,private val evidence:ProtectedEvidence,
    private val scope:ConsumableScope,private val app:String,private val environment:String,
    private val account:String,private val sku:String,private val storeId:String,
    private val key:java.security.interfaces.RSAPublicKey,private val current:()->Boolean) {
    private fun claim(receipt:PlayReceipt):VerifiedStoreObservation {
        if(!current() || account.isBlank() || receipt.state!=1 || receipt.pendingUpdate!=null ||
            receipt.products!=listOf(sku) || receipt.token.isBlank()) throw EvidenceException(EvidenceFault.mismatch)
        val b=EvidenceBinding(scope.context,app,"google",environment,scope.subject,
            LedgerIdentity.digest("google",app,environment,receipt.token),listOf(sku))
        val c=VerifiedStoreObservation.google(key,receipt.json,receipt.signature,b,app,account)
        if(c.items.single().quantity!=receipt.quantity)throw EvidenceException(EvidenceFault.mismatch)
        return c
    }
    private fun matches(c:VerifiedStoreObservation,tx:String):Boolean {
        val row=db.rows("""SELECT i.quantity FROM transaction_items i
            JOIN transactions t ON t.id=i.transaction_id AND t.context_id=i.context_id
            JOIN contexts h ON h.id=t.context_id
            JOIN config_revisions f ON f.context_id=h.id AND f.hash=h.config_hash
            JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id AND s.config_id=f.id
            WHERE t.id=? AND h.id=? AND h.subject_ref=? AND f.id=? AND s.id=? AND s.sku=?
            AND i.verified_kind='consumable' AND t.purchase_state='purchased' AND t.verification_state='locallyVerified'
            AND (SELECT count(*) FROM transaction_items WHERE transaction_id=t.id)=1""".trimIndent(),
            arrayOf(tx,scope.context,scope.subject,scope.config,storeId,sku),1).singleOrNull()
        return current() && row?.first()==c.items.single().quantity.toString() &&
            EvidenceLedger(db,evidence).load(c.binding,tx).contentEquals(c.proof)
    }
    fun revalidate(origin:SettlementOrigin,fresh:PlayReceipt):Boolean =
        origin.action=="consume" && origin.context==scope.context && matches(claim(fresh),origin.transaction)

    fun observe(receipt:PlayReceipt,now:Long,authorizeNew:(ConsumableIntent)->Boolean):ConsumableIntent {
        val c=claim(receipt)
        if(c.purchasedAt>now)throw EvidenceException(EvidenceFault.mismatch)
        val tx=TransactionReducer(db,evidence).ingest(c,now,consumableMapping=storeId).transactionId
            ?:throw EvidenceException(EvidenceFault.missing)
        if(!matches(c,tx))throw EvidenceException(EvidenceFault.mismatch)
        val id=db.rows("""SELECT d.id FROM delivery_records d JOIN transaction_items i ON i.id=d.item_id
            WHERE d.context_id=? AND i.transaction_id=? AND d.benefit_key='consumableUnits'""",
            arrayOf(scope.context,tx),1).single()[0]!!
        return delivery(receipt).authorize(id,now,authorizeNew)
    }
    fun delivery(receipt:PlayReceipt):ConsumableDelivery {
        val c=claim(receipt)
        return ConsumableDelivery(db,scope){intent,_,_->matches(c,intent.transaction)}
    }
}
