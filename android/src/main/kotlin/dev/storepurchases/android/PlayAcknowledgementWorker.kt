package dev.storepurchases.android

import android.content.Context
import android.util.Base64
import androidx.work.*
import java.security.interfaces.RSAPublicKey
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

/** Host reconstructs trusted durable configuration each process start, never from WorkData or Flutter. */
data class PlayAcknowledgementScope(val appId:String,val environment:String,val subjectRef:String,
    val signedAccountId:String,val verificationPublicKey:String,val permanentProducts:Map<String,String>,
    val maxAttempts:Long,val leaseMillis:Long,val retryMillis:Long)
interface PlayAcknowledgementHost {
    fun resolveAcknowledgementScope(contextId:String,configId:String):PlayAcknowledgementScope?
    /** Trusted epoch milliseconds, or null when unavailable. */
    fun acknowledgementTimeMillis():Long?
}
object PlayAcknowledgementWork {
    internal const val INPUT="jobId"
    internal fun name(id:String):String {require(EvidenceReference.isHandle(id));return "psdk-ack-v1-$id"}
    @JvmStatic fun enqueue(context:Context,jobId:String) {
        require(context.applicationContext is PlayAcknowledgementHost)
        val workName=name(jobId)
        val request=OneTimeWorkRequest.Builder(PlayAcknowledgementWorker::class.java)
            .setInputData(Data.Builder().putString(INPUT,jobId).build())
            .setConstraints(Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL,30,TimeUnit.SECONDS).build()
        WorkManager.getInstance(context.applicationContext).enqueueUniqueWork(workName,ExistingWorkPolicy.KEEP,request)
    }
    /** Explicit host startup seam; bounded keyset scan closes the commit/enqueue crash gap. */
    @JvmStatic fun recover(context:Context,afterJobId:String?,done:(Result<String?>)->Unit) {
        require(context.applicationContext is PlayAcknowledgementHost)
        require(afterJobId==null || EvidenceReference.isHandle(afterJobId))
        val storage=SQLiteStorage.shared(context)
        storage.initialize { state ->
            if(state.state!="ready") done(Result.failure(StorageException(state.reason?:StorageFault.io)))
            else storage.perform({ db -> db.rows("SELECT id FROM completion_jobs WHERE action='acknowledge' AND state IN ('ready','retryableFailure','inFlight','uncertain','deadlineAtRisk','blocked') AND id>? ORDER BY id LIMIT 100",arrayOf(afterJobId?:""),100).map{it[0]!!} }) { result ->
                done(result.mapCatching { ids -> ids.forEach { enqueue(context,it) }; ids.lastOrNull()?.takeIf{ids.size==100} })
            }
        }
    }
}
internal object AckFlights {
    private val active=mutableSetOf<String>()
    @Synchronized fun enter(job:String)=active.add(job)
    @Synchronized fun leave(job:String) {active.remove(job)}
}
internal data class AckJob(val id:String,val context:String,val transaction:String,val config:String,val sku:String,val definition:String,
    val digest:String,val purchasedAt:Long,val state:String,val deadline:Long?,val sourceRevision:Long,val evidenceRef:String?)
internal object AckProof {
    /** Stored original signed bytes and fresh receipt are independently verified; ack can change signed JSON. */
    fun verifyStored(proof:ByteArray,key:RSAPublicKey,binding:EvidenceBinding,scope:PlayPermanentScope,purchasedAt:Long):Boolean = runCatching {
        val prefix="play-rsa-v1|".toByteArray();require(proof.size>prefix.size && proof.copyOfRange(0,prefix.size).contentEquals(prefix))
        val colon=(prefix.size until minOf(proof.size,prefix.size+8)).first{proof[it]==58.toByte()}
        val size=proof.copyOfRange(prefix.size,colon).toString(Charsets.UTF_8).toInt();require(size in 1..ProtectedEvidence.MAX_PROOF && colon+1+size<proof.size)
        val json=proof.copyOfRange(colon+1,colon+1+size).toString(Charsets.UTF_8)
        val sig=Base64.encodeToString(proof.copyOfRange(colon+1+size,proof.size),Base64.NO_WRAP)
        val claim=VerifiedStoreObservation.google(key,json,sig,binding,scope.app,scope.account)
        claim.proof.contentEquals(proof) && claim.purchasedAt==purchasedAt && claim.items.single().quantity==1
    }.getOrDefault(false)
    fun fresh(receipt:PlayReceipt,key:RSAPublicKey,scope:PlayPermanentScope,job:AckJob):Boolean = runCatching {
        val claim=PlayReceiptVerification.purchased(scope,receipt,key)
        require(receipt.pendingUpdate==null)
        val signedAck=JSONObject(receipt.json).opt("acknowledged")
        claim.binding.identityDigest==job.digest && claim.items.single().sku==job.sku && claim.purchasedAt==job.purchasedAt && signedAck is Boolean && signedAck==receipt.acknowledged
    }.getOrDefault(false)
}
/** No Flutter/Activity dependency. All network waits outside the SQLite executor. */
class PlayAcknowledgementWorker(context:Context,params:WorkerParameters):Worker(context,params) {
    private val storage=SQLiteStorage.shared(applicationContext)
    private val clock=AndroidPlayClock()
    private val running=AtomicBoolean(false)
    private fun <T> await(start:((T)->Unit)->Unit):T {
        val f=CompletableFuture<T>();start{f.complete(it)};return f.get(35,TimeUnit.SECONDS)
    }
    private fun <T> sql(body:(SQLiteStorage)->T):T=await<kotlin.Result<T>>{storage.perform(body,it)}.getOrThrow()
    private fun <T> main(body:((T)->Unit)->Unit):T=await{done -> clock.dispatch{if(running.get() && !isStopped) try{body(done)}catch(_:Exception){/* bounded timeout */}}}
    private fun read(db:SQLiteStorage,id:String):AckJob? {
        val rows=db.rows("SELECT j.id,j.context_id,j.transaction_id,s.config_id,s.sku,s.definition_id,t.store_identity_digest,t.purchased_at,j.state,j.deadline_at,t.source_revision,t.evidence_ref FROM completion_jobs j JOIN transactions t ON t.id=j.transaction_id AND t.context_id=j.context_id JOIN transaction_items i ON i.transaction_id=t.id AND i.context_id=t.context_id JOIN store_products s ON s.id=i.store_product_id AND s.context_id=i.context_id JOIN product_definitions p ON p.id=s.definition_id AND p.context_id=s.context_id AND p.config_id=s.config_id JOIN contexts c ON c.id=j.context_id JOIN config_revisions f ON f.id=s.config_id AND f.context_id=s.context_id AND f.hash=c.config_hash WHERE j.id=? AND j.action='acknowledge' AND t.provider='google' AND s.provider='google' AND i.verified_kind='nonConsumable' AND p.kind='nonConsumable' AND i.quantity=1 AND s.base_plan='' AND s.purchase_option<>'' AND (SELECT count(*) FROM transaction_items x WHERE x.transaction_id=t.id)=1",arrayOf(id),2)
        val r=rows.singleOrNull()?:return null
        return AckJob(r[0]!!,r[1]!!,r[2]!!,r[3]!!,r[4]!!,r[5]!!,r[6]!!,r[7]!!.toLong(),r[8]!!,r[9]?.toLong(),r[10]!!.toLong(),r[11])
    }
    private fun scheduler(db:SQLiteStorage,job:AckJob,scope:PlayPermanentScope,key:RSAPublicKey):CompletionScheduler {
        val ledger=nativeEvidenceLedger(db,applicationContext)
        val binding=EvidenceBinding(job.context,scope.app,"google",scope.environment,scope.subject,job.digest,listOf(job.sku))
        return CompletionScheduler(db){ o -> o.context==job.context && o.transaction==job.transaction && o.action=="acknowledge" && o.sourceRevision==job.sourceRevision && o.evidenceRef==job.evidenceRef && read(db,job.id)?.copy(state=job.state)==job &&
            AckProof.verifyStored(ledger.load(binding,job.transaction),key,binding,scope,job.purchasedAt) }
    }
    override fun doWork():Result {
        val id=inputData.getString(PlayAcknowledgementWork.INPUT)?:return Result.failure()
        if(!EvidenceReference.isHandle(id) || inputData.keyValueMap.keys!=setOf(PlayAcknowledgementWork.INPUT)) return Result.failure()
        if(!AckFlights.enter(id)) return if(runAttemptCount<7) Result.retry() else Result.failure()
        running.set(true)
        try {return run(id)} catch(_:Exception) {return if(runAttemptCount<7 && !isStopped) Result.retry() else Result.failure()}
        finally {running.set(false);AckFlights.leave(id)}
    }
    private fun run(id:String):Result {
        val host=applicationContext as? PlayAcknowledgementHost ?: return Result.failure()
        fun now()=host.acknowledgementTimeMillis()?.takeIf{it in 0..9_007_199_254_740_991L} ?: throw StorageException(StorageFault.constraint)
        if(await<StorageSnapshot>(storage::initialize).state!="ready") return if(runAttemptCount<7) Result.retry() else Result.failure()
        var job=sql{read(it,id)} ?: return Result.failure()
        if(job.state=="completed") return Result.success()
        val start=now()
        sql{CompletionScheduler(it){false}.recoverExpired(job.context,id,start)}
        job=sql{read(it,id)} ?: return Result.failure()
        if(job.state=="inFlight") return if(runAttemptCount<7) Result.retry() else Result.failure()
        fun issue(reason:String):Result {
            val at=now();val exhausted=runAttemptCount>=7
            // WorkManager exponential backoff is a minimum, not a deadline guarantee.
            val risk=reason=="deadlineReached" || AckRetryWindow.deadlineAtRisk(at,job.deadline,runAttemptCount)
            sql{CompletionScheduler(it){false}.recoveryIssue(job.context,id,at,if(risk) "deadlineReached" else reason,exhausted)}
            return if(!exhausted && !isStopped && !risk) Result.retry() else Result.failure()
        }
        val config=host.resolveAcknowledgementScope(job.context,job.config) ?: return issue("configurationUnavailable")
        val bound=(host as? PlayPermanentHost)?.activePlayAccount()
        fun current()=host !is PlayPermanentHost || (bound!=null && host.activePlayAccount()===bound &&
            bound.acknowledgementScope(job.context,job.config)==config)
        if(!current()) return issue("configurationUnavailable")
        val scope=PlayPermanentScope(job.context,config.appId,config.environment,config.subjectRef,config.signedAccountId,job.config,config.permanentProducts)
        if(scope.app!=applicationContext.packageName || scope.permanentProducts[job.sku]!=job.definition || config.maxAttempts !in 1..32 || config.leaseMillis !in 1..300000 || config.retryMillis !in 1..86400000) return issue("configurationUnavailable")
        scope.validate()
        val policy=SettlementPolicy(config.maxAttempts,config.leaseMillis,config.retryMillis)
        val manager=main<PlayBillingManager>{it(AndroidPlayOwner.shared(applicationContext))}
        val key=main<RSAPublicKey?>{ cb -> cb(if(manager.verificationKey.configure(config.verificationPublicKey)) manager.verificationKey.requireKey() else null) } ?: return issue("configurationUnavailable")
        val snapshot=main<PlayAckSnapshot?>{manager.acknowledgementSnapshot(it)} ?: return issue("ownershipUnavailable")
        val receipt=snapshot.receipts.filter { LedgerIdentity.digest("google",scope.app,scope.environment,it.token)==job.digest }.singleOrNull() ?: return issue("ownershipUnconfirmed")
        if(!current() || !AckProof.fresh(receipt,key,scope,job)) return issue("ownershipUnconfirmed")
        if(isStopped) return if(runAttemptCount<7) Result.retry() else Result.failure()
        if(receipt.acknowledged) {
            if(!main<Boolean>{it(manager.acknowledgementSnapshotCurrent(snapshot))}) return issue("ownershipUnavailable")
            val at=now()
            val confirmed=runCatching {sql{db -> scheduler(db,job,scope,key).reconcileCompleted(job.context,id,at){true}}}.isSuccess
            return if(confirmed) Result.success() else issue("evidenceUnavailable")
        }
        if(job.state !in setOf("ready","retryableFailure")) return issue("ownershipUnconfirmed")
        val at=now();if(job.deadline==null || at>=job.deadline!!) return issue("deadlineReached")
        val lease=try {sql{db -> scheduler(db,job,scope,key).claim(job.context,id,UUID.randomUUID().toString(),at,policy)}} catch(_:Exception){return issue("evidenceUnavailable")}
            ?:return issue("ownershipUnconfirmed")
        val reservedAt=now();val reservedMono=android.os.SystemClock.elapsedRealtime()
        if(isStopped || reservedAt<at || reservedAt>=lease.until) return if(runAttemptCount<7) Result.retry() else Result.failure()
        try {sql{db -> scheduler(db,job,scope,key).validateForDispatch(lease,reservedAt)}} catch(_:Exception){return issue("evidenceUnavailable")}
        val code=main<Int?>{ cb -> manager.acknowledge(snapshot,receipt,{current() && running.get() && !isStopped && android.os.SystemClock.elapsedRealtime()-reservedMono in 0 until (lease.until-reservedAt)},cb) }
        val completedAt=now()
        if(completedAt<reservedAt) return if(runAttemptCount<7) Result.retry() else Result.failure()
        // Non-OK or lost responses require observation, including ITEM_NOT_OWNED. No blind resend.
        try {sql{db -> scheduler(db,job,scope,key).finish(lease,completedAt,if(code==0) SettlementOutcome.confirmed else SettlementOutcome.uncertain,policy)}} catch(_:Exception){return if(runAttemptCount<7) Result.retry() else Result.failure()}
        return if(code==0) Result.success() else if(runAttemptCount<7) Result.retry() else Result.failure()
    }
}
