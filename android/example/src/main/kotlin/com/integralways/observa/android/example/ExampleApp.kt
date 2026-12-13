package com.integralways.observa.android.example

import android.app.Application
import com.integralways.observa.android.Observa
import com.integralways.observa.android.ObservaConfig

class ExampleApp : Application() {
    override fun onCreate() {
        super.onCreate()
        Observa.init(this, ObservaConfig(BuildConfig.OBSERVA_KEY, BuildConfig.OBSERVA_ENDPOINT).apply {
            debug = true
            trackActivities = true
        })
    }
}
