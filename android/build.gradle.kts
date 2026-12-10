plugins {
    id("com.android.application") version "9.4.1" apply false
    id("com.google.gms.google-services") version "4.5.0" apply false
}

providers.gradleProperty("louiselmGateRun").orNull?.let { run ->
    require(run.matches(Regex("run\\.[A-Za-z0-9]{8}"))) { "louiselmGateRun must name a gradle-gate run" }
    val buildRoot = layout.projectDirectory.dir(".gate-runs/$run/build")
    allprojects {
        layout.buildDirectory.set(buildRoot.dir(name))
    }
}
