package com.bontecou.syncmd.ui.viewmodels

import androidx.lifecycle.ViewModel
import com.bontecou.syncmd.sync.OfflineQueue
import com.bontecou.syncmd.sync.QueuedOp
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.flow.StateFlow
import javax.inject.Inject

/** The offline queue for Home's "↑N queued" badges. */
@HiltViewModel
class OfflineQueueViewModel @Inject constructor(queue: OfflineQueue) : ViewModel() {
    val entries: StateFlow<Map<String, QueuedOp>> = queue.entries
}
