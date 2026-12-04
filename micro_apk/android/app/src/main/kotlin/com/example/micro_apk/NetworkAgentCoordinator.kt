package com.example.micro_apk

import java.util.ArrayDeque
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock

/**
 * Três papéis locais sem três modelos disputando o aparelho:
 * Navigator prepara; Executor é o único dono das mutações da UI;
 * Verifier mede e classifica o resultado real do Android.
 * Sem sleeps, polling ou chamadas de rede no caminho crítico.
 */
internal class NetworkAgentCoordinator {
    private data class Plan(val id: Long, val action: String, val target: String, val mutatesUi: Boolean)
    private data class Sample(val action: String, val elapsedNanos: Long, val success: Boolean)

    private val ids = AtomicLong(0)
    private val uiOwnership = ReentrantLock()
    private val samples = ArrayDeque<Sample>(512)
    private val navigator = NavigatorAgent()
    private val executor = ExecutorAgent(uiOwnership)
    private val verifier = VerifierAgent(samples)

    fun execute(action: String, args: Map<String, Any?>, operation: () -> Any): Any {
        val plan = navigator.prepare(ids.incrementAndGet(), action, args)
        val started = System.nanoTime()
        return try {
            val result = executor.run(plan, operation)
            verifier.observe(plan, result, System.nanoTime() - started)
            result
        } catch (error: Exception) {
            // Falhas lançadas também entram nas métricas do Verifier antes de subir.
            verifier.observe(plan, mapOf("success" to false), System.nanoTime() - started)
            throw error
        }
    }

    fun snapshot(): Map<String, Any?> = verifier.snapshot()

    private class NavigatorAgent {
        fun prepare(id: Long, action: String, args: Map<String, Any?>): Plan {
            val target = sequenceOf("text", "package", "query", "key", "operation")
                .mapNotNull { args[it]?.toString()?.trim()?.takeIf(String::isNotEmpty) }
                .firstOrNull()?.take(160).orEmpty()
            val readOnly = action in setOf(
                "phone_agent_status", "phone_window_capabilities",
                "phone_window_list", "phone_window_read"
            )
            return Plan(id, action, target, !readOnly)
        }
    }

    private class ExecutorAgent(private val ownership: ReentrantLock) {
        fun run(plan: Plan, operation: () -> Any): Any {
            if (!plan.mutatesUi) return operation()
            ownership.lock()
            try { return operation() } finally { ownership.unlock() }
        }
    }

    private class VerifierAgent(private val history: ArrayDeque<Sample>) {
        @Synchronized
        fun observe(plan: Plan, result: Any, elapsedNanos: Long) {
            val success = when (result) {
                is Boolean -> result
                is Map<*, *> -> result["success"] != false && result["ok"] != false
                is String -> !(
                    result.startsWith("ERRO:", true) ||
                    result.startsWith("APP_NAO_DISPONIBILIZOU_JANELA") ||
                    result.startsWith("JANELA_NAO_ENCONTRADA") ||
                    result.startsWith("JANELA_FLUTUANTE_NAO_SUPORTADA")
                )
                else -> result != null
            }
            if (history.size == 512) history.removeFirst()
            history.addLast(Sample(plan.action, elapsedNanos.coerceAtLeast(0L), success))
        }

        @Synchronized
        fun snapshot(): Map<String, Any?> {
            val all = history.toList()
            val sorted = all.map { it.elapsedNanos / 1_000_000.0 }.sorted()
            fun percentile(p: Double): Double =
                if (sorted.isEmpty()) 0.0 else sorted[((sorted.size - 1) * p).toInt().coerceIn(0, sorted.lastIndex)]
            val byAction = all.groupBy { it.action }.mapValues { (_, values) ->
                val times = values.map { it.elapsedNanos / 1_000_000.0 }.sorted()
                mapOf(
                    "count" to values.size,
                    "successes" to values.count { it.success },
                    "failures" to values.count { !it.success },
                    "p50Ms" to (if (times.isEmpty()) 0.0 else times[(times.size - 1) / 2]),
                    "p95Ms" to (if (times.isEmpty()) 0.0 else times[((times.size - 1) * 0.95).toInt()])
                )
            }
            return mapOf(
                "engine" to "NETWORK Native Fast Agents",
                "roles" to listOf("navigator", "executor", "verifier"),
                "singleUiOwner" to true,
                "samples" to all.size,
                "successes" to all.count { it.success },
                "failures" to all.count { !it.success },
                "p50Ms" to percentile(0.50),
                "p95Ms" to percentile(0.95),
                "actions" to byAction,
                "measurement" to "Tempo local observado no serviço Android; não inclui latência do app, animações ou rede."
            )
        }
    }
}
