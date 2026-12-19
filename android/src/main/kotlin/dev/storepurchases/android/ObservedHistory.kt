package dev.storepurchases.android

/** Native-only input from a trusted account resolver, not authentication. */
internal data class ObservedHistoryScope(val context:String,val app:String,val provider:String,val environment:String,val subject:String,val config:String,val epoch:Long)
internal data class ObservedHistoryCursor(val scope:ObservedHistoryScope,val position:LedgerHistoryCursor)
internal data class ObservedHistoryPage(val entries:List<LedgerHistoryEntry>,val snapshotRevision:Long,val next:ObservedHistoryCursor?) {
    val source get() = "locallyObserved"
    val coverage get() = "partial"
}
/** Immutable observation history, not a snapshot of mutable transactions. */
internal class ObservedHistory(private val db:SQLiteStorage) {
    fun read(scope:ObservedHistoryScope,limit:Int,cursor:ObservedHistoryCursor?=null):ObservedHistoryPage {
        var output: ObservedHistoryPage?=null
        db.transaction {
            if(scope.epoch<=0 || (cursor!=null && cursor.scope!=scope) || db.rows("SELECT id FROM contexts WHERE id=? AND app_id=? AND provider=? AND environment=? AND subject_ref=? AND config_hash=? AND epoch=?",arrayOf(scope.context,scope.app,scope.provider,scope.environment,scope.subject,scope.config,scope.epoch.toString()),1).size!=1) throw StorageException(StorageFault.constraint)
            val page=LedgerRepository(db).history(scope.context,limit,cursor?.position)
            val entries=page.entries.map { it.copy(source=if(it.source in setOf("nativeStore","server","migration","host","checkoutResolution","appleSubscription")) it.source else "unknown") }
            output=ObservedHistoryPage(entries,page.snapshotRevision,page.next?.let { ObservedHistoryCursor(scope,it) })
        }
        return output ?: throw StorageException(StorageFault.corrupt)
    }
}
