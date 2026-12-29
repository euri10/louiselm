# Changelog

## [0.3.1](https://github.com/euri10/louiselm/compare/capture-v0.3.0...capture-v0.3.1) (2026-12-29)


### Bug Fixes

* **capture:** remove the cancelled managed phone setup ([c6bb48e](https://github.com/euri10/louiselm/commit/c6bb48e607384c4bbfa63e2ba6db48adb1d97cb1))

## [0.3.0](https://github.com/euri10/louiselm/compare/capture-v0.2.1...capture-v0.3.0) (2026-12-28)


### Features

* **capture:** send a paired phone its Firebase app settings ([c95719a](https://github.com/euri10/louiselm/commit/c95719a528504df45aa89ec8c11d4f9fbffb0dbe))

## [0.2.1](https://github.com/euri10/louiselm/compare/capture-v0.2.0...capture-v0.2.1) (2026-12-28)


### Bug Fixes

* **capture:** confirm phone revocation and check pairing at upload completion ([5364d47](https://github.com/euri10/louiselm/commit/5364d47ab050ea3cde24b9357143015124f72b3f))

## [0.2.0](https://github.com/euri10/louiselm/compare/capture-v0.1.0...capture-v0.2.0) (2026-12-27)


### ⚠ BREAKING CHANGES

* **phone:** say the same thing about a Session as Neovim
* **attention:** Attention and receiver interfaces require revision 2. Update the plugin, capture service and Android app together.
* **attention:** request status requires scope and origin identifiers.

### Features

* **android:** change Session settings ([178abdc](https://github.com/euri10/louiselm/commit/178abdcb907484bc96c778139d7cd87b4b3b63fc))
* **android:** open Sessions for reading and compose on Reply ([ce6078d](https://github.com/euri10/louiselm/commit/ce6078ddcf8443d5b70b618d4fafc2b62bd1797d))
* **android:** show durable Run progress ([d8c6c54](https://github.com/euri10/louiselm/commit/d8c6c543f29eb92c8c86714f6503fd686a5fd583))
* **android:** show prepared Run reviews ([a67dd17](https://github.com/euri10/louiselm/commit/a67dd17553caa397bbac5eae5375bcfe5dae50ed))
* **attention:** improve Android inbox ([faa1b79](https://github.com/euri10/louiselm/commit/faa1b7910556403a7c63f8b24d71dfc5d8f67fda))
* **attention:** persist supply conditions ([6d3714f](https://github.com/euri10/louiselm/commit/6d3714f54deaa65d1ff5a04ea8cd7c22e9f1edbf))
* **attention:** retain saved decisions ([54c72a0](https://github.com/euri10/louiselm/commit/54c72a0e84f4c84c4cd2c5e7fe96ef3f703b38a6))
* **capture:** admit owner-bound Run ([6bb7ebe](https://github.com/euri10/louiselm/commit/6bb7ebefb6a299206bd83902d96aed1a18423f4f))
* **capture:** authorize Session Close and recover owner evidence ([95998e9](https://github.com/euri10/louiselm/commit/95998e9fe9e0209c1a331d6caad06d037d80fa1c))
* **capture:** bind grants to project roots ([8859982](https://github.com/euri10/louiselm/commit/8859982950fa5899b4333df535d534762641e3e3))
* **capture:** bind source freeze to project ([cc2ee49](https://github.com/euri10/louiselm/commit/cc2ee49bbb4287f33c9d9b963ab930ba42876254))
* **capture:** confirm legacy project scope ([209bb55](https://github.com/euri10/louiselm/commit/209bb55cfbf68d31dbaf5fa093c9a49092409432))
* **capture:** enforce phone workspace grants ([63b92dd](https://github.com/euri10/louiselm/commit/63b92ddc29b990ce623abd962babe8f9a0afd5b7))
* **capture:** fence Run projection reads ([7c6b23e](https://github.com/euri10/louiselm/commit/7c6b23eb8288d962848483eb401a03e738eccfd3))
* **capture:** open published waiting drafts ([7344651](https://github.com/euri10/louiselm/commit/7344651ca6633e06f4ec5509f41e65b853d7fb6c))
* **capture:** publish reviewed Run drafts ([b36611d](https://github.com/euri10/louiselm/commit/b36611d43c9b957a553b4d139e859d92334f60b0))
* **capture:** read pairings through held root ([f665dfc](https://github.com/euri10/louiselm/commit/f665dfc41cfab4e7adaca9196f7a1f4a4d78de84))
* **capture:** retain phone action evidence ([b20b705](https://github.com/euri10/louiselm/commit/b20b705d62403514e4f3668e345e08989dfaa527))
* **capture:** retain phone project scope ([85fd565](https://github.com/euri10/louiselm/commit/85fd56543acf619851382e9855d9a09a4af9d8a4))
* **capture:** retain prepared Run snapshots ([ca1725e](https://github.com/euri10/louiselm/commit/ca1725e26cacf6bc227732a6ef48fc424d4bcf24))
* **capture:** retain Run project binding ([72da8b7](https://github.com/euri10/louiselm/commit/72da8b7f6e97bd7daf7d6a08c72bb925df79cf03))
* **capture:** retain source checkout proof ([948548c](https://github.com/euri10/louiselm/commit/948548c0b4428bbf9c225dc1fc0f2929c71b4efb))
* **capture:** validate live Session page v5 and preserve list v4 ([552b223](https://github.com/euri10/louiselm/commit/552b2238700cd838f4342d20e1691901f59e9cc7))
* **capture:** verify phone control frames ([879277f](https://github.com/euri10/louiselm/commit/879277fcbae1bf92621bc35db71a526a2ed2c0a5))
* **control:** freeze phone wire contract ([32dffb5](https://github.com/euri10/louiselm/commit/32dffb5841d2513bf139c752d14d6522f2b9de73))
* **phone:** acknowledge only the displayed unread Session answer ([7233481](https://github.com/euri10/louiselm/commit/7233481debff994558aa34ec7cf5c54d763743fe))
* **phone:** admit exact Session prompts ([0e2a662](https://github.com/euri10/louiselm/commit/0e2a662121faf30871671f63761b4baaa7aaae37))
* **phone:** answer structured question sets ([61d87f3](https://github.com/euri10/louiselm/commit/61d87f371e70ab14615e97cb17dac3eb55c907e0))
* **phone:** authenticate acting inline ([6c26242](https://github.com/euri10/louiselm/commit/6c26242c2f4608a25eddd2af69cc6b6b52b2b535))
* **phone:** bind signed Stop to turn ([3cf6eb5](https://github.com/euri10/louiselm/commit/3cf6eb5266d6903fc3458c1560151262091d0f15))
* **phone:** clear read notifications on a verified foreground refresh ([9625977](https://github.com/euri10/louiselm/commit/9625977cb7bab8913724e2d7d20ee1690fb83341))
* **phone:** consume managed registration ([383e973](https://github.com/euri10/louiselm/commit/383e973aa7075c06314aa4176d9a6e263e2a1b1f))
* **phone:** create scoped Sessions ([27587b9](https://github.com/euri10/louiselm/commit/27587b93a7aa0a3ac2952ce3a021a1207c80b6c5))
* **phone:** define saved review requests ([ad84069](https://github.com/euri10/louiselm/commit/ad8406973afb72015931c8fa6d83f704428b7a19))
* **phone:** define signed Send payload ([00e67e3](https://github.com/euri10/louiselm/commit/00e67e303bb1beafba653ed1d4a17b036676950c))
* **phone:** deliver authorized Session prompts ([204bf71](https://github.com/euri10/louiselm/commit/204bf71e44c2dd5a47d402c9cb56ffee7759577f))
* **phone:** deliver saved review pages ([75f5bcf](https://github.com/euri10/louiselm/commit/75f5bcf18d3c7856082f6c46bd5fb7ac76896902))
* **phone:** deliver signed Answer ([9a30606](https://github.com/euri10/louiselm/commit/9a30606cb1ab3b9f8386a92ce44b0e1c20868ae2))
* **phone:** discover prepared drafts ([07a7ada](https://github.com/euri10/louiselm/commit/07a7adad038428986e43091e4040bca36c51b947))
* **phone:** distinguish editor exit from incomplete discovery ([54383fd](https://github.com/euri10/louiselm/commit/54383fde179805f624332d39bef075ec05b09fd4))
* **phone:** enable promptless Session reads ([6cbcdcc](https://github.com/euri10/louiselm/commit/6cbcdcc2a3f89bf620f62f0b2492a9baa8c293eb))
* **phone:** expose active turn identity ([4146e28](https://github.com/euri10/louiselm/commit/4146e284093e3f55b09285c113ee47cfb3d8c0e3))
* **phone:** fence live Run ownership ([3e67ce9](https://github.com/euri10/louiselm/commit/3e67ce9baab65c3a8685dccb91753959f42aa185))
* **phone:** fence native action admission ([d73c0ba](https://github.com/euri10/louiselm/commit/d73c0ba57979dca4d9fb561944ecf8247ad011df))
* **phone:** guide pairing and laptop approval from Android and Neovim ([628dbfb](https://github.com/euri10/louiselm/commit/628dbfb6f2fcb6ba85315a8e23da0ad21cd93ce3))
* **phone:** inspect exact owner evidence ([8346db9](https://github.com/euri10/louiselm/commit/8346db974f04f625117896f02477efa6af763cf1))
* **phone:** keep approved Session reads when actions are off ([7aea0d2](https://github.com/euri10/louiselm/commit/7aea0d2a3a5e05687191568792921ad8094736eb))
* **phone:** keep the last exchange visible and fold tools and thinking ([f2ea137](https://github.com/euri10/louiselm/commit/f2ea137ea06fbb15b7c403a3d56fb9671c044039))
* **phone:** manage shared session queue ([6c35f2f](https://github.com/euri10/louiselm/commit/6c35f2f80c73ddf4e3133eeb82b157b7be7cb2d6))
* **phone:** mark pending questions and plans ([12809d8](https://github.com/euri10/louiselm/commit/12809d84b02308cd88ba7ed617479dcc90f03e6d))
* **phone:** offer or withdraw the current project from Neovim (louiselm-fvihx.21) ([662d49d](https://github.com/euri10/louiselm/commit/662d49d05b845ed5709b93b71e8ffa2d9030ac18))
* **phone:** open Session Attention on Android ([c33d2fd](https://github.com/euri10/louiselm/commit/c33d2fd9b8212e9cf52ed27a09fb57c3267fb3f5))
* **phone:** open the originating Session from private notifications ([c3667ee](https://github.com/euri10/louiselm/commit/c3667ee6cff48e026fdb746ed41f3923a1900529))
* **phone:** persist personal Send startup ([c276a39](https://github.com/euri10/louiselm/commit/c276a39c57b76500829a17ef28c38ae0204ba76f))
* **phone:** prepare managed receiver writer ([167b73f](https://github.com/euri10/louiselm/commit/167b73ff0c532bad15fb70367231b863dbc9fbb0))
* **phone:** read exact prepared drafts ([212dc6b](https://github.com/euri10/louiselm/commit/212dc6b7f909b6022cf1d4da843e1d4415a0dd9b))
* **phone:** read Run-owned Sessions ([61c63f4](https://github.com/euri10/louiselm/commit/61c63f43318607f736cc0f646b66ac2dc24beafb))
* **phone:** read scoped durable Runs ([1003bad](https://github.com/euri10/louiselm/commit/1003bad21f98355813adb4c8cdc950b87a9e8930))
* **phone:** record removed queued sends ([90f4030](https://github.com/euri10/louiselm/commit/90f4030185848796262e7de2be83f1445dac6ada))
* **phone:** relay guarded settings actions ([2291398](https://github.com/euri10/louiselm/commit/22913982251a606942ac564946e1bc572246530e))
* **phone:** remove completed Send details ([8449f1b](https://github.com/euri10/louiselm/commit/8449f1b2278902b2f09c6735290625d39a0be341))
* **phone:** request exact Session Stop ([5f2fdc9](https://github.com/euri10/louiselm/commit/5f2fdc912f6849d4ee5d7237a60da19588ad8d7f))
* **phone:** retain native action phases ([71aeef6](https://github.com/euri10/louiselm/commit/71aeef6882d8afad7b0d1d2e0e75566761b959e0))
* **phone:** review plans from Android ([0712863](https://github.com/euri10/louiselm/commit/0712863b855562949d5d8474c00c4fd4db81d493))
* **phone:** review scoped Session choices ([f239beb](https://github.com/euri10/louiselm/commit/f239beb677267c2a48813a0f8f33cdb6aa2b7708))
* **phone:** route signed Session discovery ([187c066](https://github.com/euri10/louiselm/commit/187c066fcc03913e219f6ac3a4717f2ed5e20760))
* **phone:** say the same thing about a Session as Neovim ([7adeb5b](https://github.com/euri10/louiselm/commit/7adeb5b87e7196e9f49a5fe9291721e0e8ba99aa))
* **phone:** send reviewed drafts safely ([67f34a3](https://github.com/euri10/louiselm/commit/67f34a3eb95600b7ffa47344b4bb5afe22d95fd2))
* **phone:** send scoped Session cards and unread state in list v2 ([71adb98](https://github.com/euri10/louiselm/commit/71adb985a964e206b286d5ecef13a1b82eaa3e6f))
* **phone:** serialize local registrars ([bbcd1b1](https://github.com/euri10/louiselm/commit/bbcd1b17b0b137bc103f4b169caf9594f00b7e00))
* **phone:** serve scoped action history ([06a546e](https://github.com/euri10/louiselm/commit/06a546e22c4c647ed76ec7adebc24a5989ac0971))
* **phone:** show accepted Session queue ([e1a69f5](https://github.com/euri10/louiselm/commit/e1a69f5325d850baf2a7938413adc93f65a2a048))
* **phone:** show confirmed Session settings ([efbbe8a](https://github.com/euri10/louiselm/commit/efbbe8ae5a139e683291fed86f6368fa73288f3e))
* **phone:** show current permission request ([776d2b8](https://github.com/euri10/louiselm/commit/776d2b854fd607f946f49eab8238b716178b74dc))
* **phone:** show history source gaps ([3dfe638](https://github.com/euri10/louiselm/commit/3dfe638bc6d81c299aa7a423e6b2fad526f29870))
* **phone:** show how many Sessions the read grant hides ([4a161ea](https://github.com/euri10/louiselm/commit/4a161ea4b14df440d1a6d7ffc339f71c1b30bb16))
* **phone:** show saved decision status ([6b72992](https://github.com/euri10/louiselm/commit/6b7299290c6751cf2e63cfa63cc4080d8e99d45c))
* **phone:** stage host reference candidate ([a9767f0](https://github.com/euri10/louiselm/commit/a9767f03fb7f4b68d3d9552771d1db7adeddd2a9))
* **phone:** verify replacement dispatch ([e3ba70b](https://github.com/euri10/louiselm/commit/e3ba70bf472db56d89302fc352e8a976267a0921))
* **run:** admit registered owner binding ([c589c33](https://github.com/euri10/louiselm/commit/c589c331cee3aa3b22018c8cf63fef91cce1c778))
* **run:** expose loadSession capability ([495b956](https://github.com/euri10/louiselm/commit/495b956e2d00665634fb6b19297c776a102783bd))
* **run:** fence unused Run UUIDs ([6ecbd56](https://github.com/euri10/louiselm/commit/6ecbd56d19dd1892afce76dd598be1febe8ce41e))
* **voice:** add archive foundations ([ccd06f7](https://github.com/euri10/louiselm/commit/ccd06f70020df2dd0bf572103acf7c2d93db3fc1))
* **voice:** authorize recording jobs ([a1d5465](https://github.com/euri10/louiselm/commit/a1d5465c3c8b7a6c65dd252cd7ee06ec04c9f664))
* **voice:** review protected archive results ([dde455d](https://github.com/euri10/louiselm/commit/dde455dc586e8a28dcc400ac14dbdfa8b92ef968))


### Bug Fixes

* **attention:** accept large agent frames ([5484b69](https://github.com/euri10/louiselm/commit/5484b691a713851491329cf916f805cd4d8a6f3a))
* **attention:** create private handoff directories before editor exit can observe them ([1b308cd](https://github.com/euri10/louiselm/commit/1b308cd38c420016a980ecd19de3c3a2a6a3c922))
* **attention:** dismiss stopped turns safely ([388de2c](https://github.com/euri10/louiselm/commit/388de2cab438d1f644ab49a1711586cbe29d3c55))
* **attention:** dismiss stopped turns under approved roots and report partial results ([b13a9c8](https://github.com/euri10/louiselm/commit/b13a9c810428fbb1517fe538129493980395eaa9))
* **attention:** keep dismissed turns gone across restarts ([0ae0784](https://github.com/euri10/louiselm/commit/0ae078495d166b31883624fad26e8e2813a551bc))
* **attention:** recognize local turns from an earlier kernel boot ([e9cee32](https://github.com/euri10/louiselm/commit/e9cee32306612a30dad944d9151e70463793974c))
* **attention:** retain verified exits until Capture saves the proof ([c5081ac](https://github.com/euri10/louiselm/commit/c5081ac45feedb64a4d03c0e24cd904b27e735a6))
* **attention:** retire verified proofs after durable dismissal ([aab5f5a](https://github.com/euri10/louiselm/commit/aab5f5aa5e1130e168f432022e16be2dc808a8e3))
* **capture:** handle notification status lock contention ([a315ed6](https://github.com/euri10/louiselm/commit/a315ed607cd1142302dc3d22b9558b91b794c18f))
* **capture:** isolate damaged transcripts and prevent automatic resubmission ([4f943f8](https://github.com/euri10/louiselm/commit/4f943f87dcb2b7ae39a2bfa2d65f8811df2696a9))
* **capture:** isolate one-shot blocking work ([223c339](https://github.com/euri10/louiselm/commit/223c339086da7375526314b8fd98c8e694c29a33))
* **capture:** keep editor discovery usable after a short-lived Neovim ([9860ea9](https://github.com/euri10/louiselm/commit/9860ea91ef59e06e931490992ac0f08cd1add62b))
* **capture:** keep managed registration failures out of personal Send ([9d7c445](https://github.com/euri10/louiselm/commit/9d7c445f03121678a8f1bf2b279ba169630990e7))
* **capture:** keep pairing QR codes at version 8 across tokens ([a755f2d](https://github.com/euri10/louiselm/commit/a755f2d313cb056ae6a281228e177f7049bbb609))
* **capture:** persist the native phone fence in one reservation ([e6a2bc9](https://github.com/euri10/louiselm/commit/e6a2bc985b2c79464ffca06c9bbb016329514bef))
* **capture:** redact phone credentials and setup codes in diagnostics (louiselm-heodv) ([0207907](https://github.com/euri10/louiselm/commit/02079077ef6fc9ca9f4d1c44b7c4b28c99226129))
* **capture:** refuse new phone actions after evidence loss ([45d5bba](https://github.com/euri10/louiselm/commit/45d5bbaa14cca0564c1276bc9d44865bc4dc79b1))
* **capture:** reject empty audio before publishing recordings ([c67b94a](https://github.com/euri10/louiselm/commit/c67b94a28347b52a2484953153e4718a56ef20ed))
* **capture:** replace transcription default ([8155389](https://github.com/euri10/louiselm/commit/8155389e9d44c97a1142289dde6d591abc0691a8))
* **capture:** reserve phone admin ownership before publishing evidence ([3334844](https://github.com/euri10/louiselm/commit/33348448b7e772f504136c2543e8876cd6609e78))
* **capture:** retain selectable project roots ([77caa91](https://github.com/euri10/louiselm/commit/77caa91d9c8ed70b84757dd6cc31d94b53850a38))
* **capture:** start pairing socket on boot ([cf52792](https://github.com/euri10/louiselm/commit/cf52792959099959d237364f19589e550404ed08))
* **health:** explain outdated phone helper ([e2a9deb](https://github.com/euri10/louiselm/commit/e2a9deb613fa42774ee2160e29eb73c7fd6d56dc))
* **phone:** accept interruptions for dispatched queue and replacement prompts ([2497b08](https://github.com/euri10/louiselm/commit/2497b08d5daa82021165f4a8dbc58879edc62924))
* **phone:** advance past omitted history ([df061ec](https://github.com/euri10/louiselm/commit/df061ec7df8cab896c50525496e7c5ee2b9ffffa))
* **phone:** align copy with Act period ([1d2d84e](https://github.com/euri10/louiselm/commit/1d2d84eadef3dae79c23ab5894d242f1ab307e4c))
* **phone:** allow distinct queued Sends ([e3c15be](https://github.com/euri10/louiselm/commit/e3c15befbb28f10abe509113ce1030ea9624bee0))
* **phone:** bind each comparison to the first submitted key pair ([895c554](https://github.com/euri10/louiselm/commit/895c554738eb5da81460f901765bcb03a966a5d5))
* **phone:** bind evidence to generation ([8434c70](https://github.com/euri10/louiselm/commit/8434c7004182eaeb36016e2a1e0b2104f742b148))
* **phone:** bind guards to store kind ([21e8ec0](https://github.com/euri10/louiselm/commit/21e8ec057030ac7dc69bb513ac81be201a321881))
* **phone:** bind history to its original period ([175ec5e](https://github.com/euri10/louiselm/commit/175ec5e76575bcfdbf5002e20dea8ef4a2d2ca52))
* **phone:** bind owner generation checks ([c6ec21e](https://github.com/euri10/louiselm/commit/c6ec21e5f3ec1516fc446897ab98ea7184d257f9))
* **phone:** bound pairing lock waits ([83d0bbd](https://github.com/euri10/louiselm/commit/83d0bbd6f729b14ebef507d4157a6788e89bbcdb))
* **phone:** bound permission response storage ([e771f5f](https://github.com/euri10/louiselm/commit/e771f5f9394c2d551b94cd27ec12a0b1cbba8c3d))
* **phone:** carry confirmed tool denials through live and saved history (louiselm-fvihx.43) ([5ab05fe](https://github.com/euri10/louiselm/commit/5ab05fec223378858efb39478b27c8c5dc1938e9))
* **phone:** clarify stale Session guidance ([ab928fb](https://github.com/euri10/louiselm/commit/ab928fb8235746286306ff71fd1d61979d710ce3))
* **phone:** clean owner-fenced Sends ([9357b7c](https://github.com/euri10/louiselm/commit/9357b7cf228cb174ef5e8cc1a3e13547ef39ed15))
* **phone:** clean up fenced personal actions ([787ffcf](https://github.com/euri10/louiselm/commit/787ffcf19ad73aca715437dc555809d25cd79f46))
* **phone:** clean up proven queue actions ([f67159d](https://github.com/euri10/louiselm/commit/f67159d660196ddd3aeec296216c3dbd6beead00))
* **phone:** count suspend in working periods ([0182464](https://github.com/euri10/louiselm/commit/01824646a248c7ed3ce2ab32c8c908c572b2ec43))
* **phone:** cut detached controller sockets ([4be4ac1](https://github.com/euri10/louiselm/commit/4be4ac10c913d5605409ff0f468989321687f503))
* **phone:** encode Run reads consistently ([e0759e0](https://github.com/euri10/louiselm/commit/e0759e0c9eb80b645084671c230586b2f7345e21))
* **phone:** explain blocked replies and verify repeat delivery ([7f6353a](https://github.com/euri10/louiselm/commit/7f6353a75af2c32abe60cfb61d93bcc9c7215f60))
* **phone:** fence revoked queued work ([20b9738](https://github.com/euri10/louiselm/commit/20b97382ab5cfb2ec967cc616427ff35a4fe21a8))
* **phone:** guard pairing descriptor aliases ([42e7a96](https://github.com/euri10/louiselm/commit/42e7a96f2b5b3421a8df3f79b334db1a7b9ee600))
* **phone:** guard queue actions ([edc90fb](https://github.com/euri10/louiselm/commit/edc90fb51cc8f7474fcccd0cc8104d3da28d0f2d))
* **phone:** guard unresolved action dependencies ([fba38f9](https://github.com/euri10/louiselm/commit/fba38f9ca00ba6439b338e19ebd780a274af3d01))
* **phone:** isolate damaged grant startup ([6df7af3](https://github.com/euri10/louiselm/commit/6df7af3114a942b9aff582779e185da399d3a670))
* **phone:** keep late notifications useful ([8659f88](https://github.com/euri10/louiselm/commit/8659f88aeea0d669af7ba7d031034fbb1372aef3))
* **phone:** let resumed Sessions mark a new answer as read ([64e4b3b](https://github.com/euri10/louiselm/commit/64e4b3b4b9404cfc181127aa40e1840cb3fcf0c6))
* **phone:** name selection permission precisely ([b9f1184](https://github.com/euri10/louiselm/commit/b9f1184c4e93f18885b2ce09cc699a2d04701b64))
* **phone:** preserve reads across unlock ([3208792](https://github.com/euri10/louiselm/commit/3208792dcc49fe67a6b2b448942baa489a3cd761))
* **phone:** recover legacy project grants ([e436e2a](https://github.com/euri10/louiselm/commit/e436e2a4a3fac870f50ed09a25bdaebfce13251d))
* **phone:** recover lost sends without replay ([43d6402](https://github.com/euri10/louiselm/commit/43d640203f826be7bdc900f813b40c4eb624f017))
* **phone:** refuse ambiguous action stores ([ae7812e](https://github.com/euri10/louiselm/commit/ae7812ec5e648e3fee0e3c06dcd0acdc9f0c286f))
* **phone:** refuse unavailable Send early ([fb374bf](https://github.com/euri10/louiselm/commit/fb374bf31f8475b02418380e96e8e8f53e2a4be2))
* **phone:** refuse unproved offline revoke ([d80cadb](https://github.com/euri10/louiselm/commit/d80cadb1181c75d77ce2b9be93e79b7b88230aaa))
* **phone:** reject blocking special files ([f69b0a6](https://github.com/euri10/louiselm/commit/f69b0a6b57e3feacda92d35781ea9850ab72651f))
* **phone:** report unchecked projects without hiding verified Sessions ([5be9750](https://github.com/euri10/louiselm/commit/5be9750b980806b9e7ce3032df19e3595c40d635))
* **phone:** require legacy scope approval ([6ec07f5](https://github.com/euri10/louiselm/commit/6ec07f5107425004e92ca1bca8afec6eca307c97))
* **phone:** retain native action outcomes ([fc8bf03](https://github.com/euri10/louiselm/commit/fc8bf03e2e00f06912186d9aa627cc29e9788552))
* **phone:** retain reads without registrar ([8df311c](https://github.com/euri10/louiselm/commit/8df311cf281edb1903f1deb7b2ac40627515c78c))
* **phone:** retain replacement linkage ([c2d3082](https://github.com/euri10/louiselm/commit/c2d3082693b2709795973471afecd79ac772cfc4))
* **phone:** retire the Attention inbox and protect Session details ([58da857](https://github.com/euri10/louiselm/commit/58da8573d59decd24b5bc1ab50582459fb84dfc5))
* **phone:** revoke pairing on write failure ([16359e3](https://github.com/euri10/louiselm/commit/16359e31bc275d9472ebed23e1a0ab9d769fa77f))
* **phone:** serialize evidence reports ([7d0cc14](https://github.com/euri10/louiselm/commit/7d0cc14fae9d5e016b56c0b29ed1483650b9963c))
* **phone:** serialize receiver cutoff ([352b6d2](https://github.com/euri10/louiselm/commit/352b6d2bde048142968711c4b403da76c74db582))
* **phone:** show verification plan identity ([4c3bab2](https://github.com/euri10/louiselm/commit/4c3bab22d3f971579c01b43b01b4460e0a460a6c))
* **phone:** show when a usage limit ends and free Send afterwards ([9754625](https://github.com/euri10/louiselm/commit/975462589dcb3768fd5523581123c4e286ce406f))
* **phone:** stage evidence updates ([ef943dd](https://github.com/euri10/louiselm/commit/ef943dd78f889dab579f6d2f114ada8e2c2f7c39))
* **phone:** validate fence before reservation ([898f2f8](https://github.com/euri10/louiselm/commit/898f2f83f06a2c2f0c6ae6d0993ebdecce27ee42))
* **phone:** verify boot clock descriptors ([84be457](https://github.com/euri10/louiselm/commit/84be457c72643b262114795c251fb814eed9b981))
* **phone:** verify editor clock descriptor ([55b621c](https://github.com/euri10/louiselm/commit/55b621c92c7b74930d4743c2f10bf817019f9000))
* **phone:** verify receiver process descriptors ([fbe8de9](https://github.com/euri10/louiselm/commit/fbe8de9c51ad631b4d15937994ce0e928bffa73a))
* retain withdrawal alerts for parked pins ([1ce4b16](https://github.com/euri10/louiselm/commit/1ce4b164315f5638548958d294c8388a4f7572dd))
* **run:** refuse UUID casing aliases ([a4489da](https://github.com/euri10/louiselm/commit/a4489dac8905c7375e1ca732078796feea7d5962))
* **runs:** guard expired Park releases by tracker and claim revision ([635cca3](https://github.com/euri10/louiselm/commit/635cca33950f1432907c318a823f66761c046d9c))
* **session:** settle unfinished tools when a prompt ends cancelled ([7dc7cbf](https://github.com/euri10/louiselm/commit/7dc7cbfc1b3860f3c238714d89d6c04587e45d54))
* **voice:** page large archived transcripts ([f7bed4d](https://github.com/euri10/louiselm/commit/f7bed4d335ac8b4de9ea2ec9074ed7bbc8595ce6))

## 0.1.0 (2026-10-08)


### ⚠ BREAKING CHANGES

* **capture:** transcription reads LOUISELM_CAPTURE_OPENAI_API_KEY; OPENAI_API_KEY is no longer accepted.
* **cli:** put skills options after concrete subcommands.
* **capture:** enabled capture, Run and Attention integrations require a capture companion advertising interface 1. Update the companion before reloading the plugin; core chat remains independent.
* **push:** deploy receiver and Android together. Registration uses PUT /v1/attention/installation with fid; the token endpoint is removed. Registry schema 3 retires old targets until Android registers its FID.
* **config:** optional editor and service capabilities default off. Explicit choices preserve core chat and retained Run obligations.
* **attention:** AttentionStore::new requires an explicit RunStore.
* **rust:** Rust capture request APIs now borrow their inputs.
* **pairing:** v2 pairing QR payloads now use compact field names; receiver and Android app must be upgraded together.
* **capture:** pairing registry state uses schema version 2 and Android upload state now persists an explicit receiver owner.
* **capture:** pairing QR v1, serve --bind, pair --url, and capture.receiver_url are removed. Configure one private receiver profile before pairing.
* **capture:** add durable speech intake

### Features

* **android:** add opt-in Attention notifications ([37de434](https://github.com/euri10/louiselm/commit/37de434f6f4410712fcce4cda0644bced1c278c1))
* **attention:** add private mobile inbox ([4a8d8b9](https://github.com/euri10/louiselm/commit/4a8d8b905ea18b02e61657f9feaa781995714827))
* **attention:** add skill posture alerts ([60183d7](https://github.com/euri10/louiselm/commit/60183d7a3c726efdddd006a0e8176d1fe26cdc3e))
* **attention:** wire broker state into Neovim ([ed737fe](https://github.com/euri10/louiselm/commit/ed737fe8c04c23a06b0716c402d598d3f5e76eb0))
* **broker:** add lifecycle recovery foundations ([2619dd7](https://github.com/euri10/louiselm/commit/2619dd7da65558eb13198cae45418fe55731b5f3))
* **broker:** persist skill admission requests ([2a94e15](https://github.com/euri10/louiselm/commit/2a94e15b9001fba47abf92704bc17a6d4df743e6))
* **broker:** propagate skill quarantine ([fc2fdea](https://github.com/euri10/louiselm/commit/fc2fdeab3f262ed655370a6db37ba8e2d9b188ab))
* **capture-service:** expose Generator reservations on the run CLI ([2963cb1](https://github.com/euri10/louiselm/commit/2963cb148a0297a4d3fa656b2c4e099a690b1b81))
* **capture:** add durable speech intake ([ba19b8a](https://github.com/euri10/louiselm/commit/ba19b8acf8781a27beea1bafdc01eb3fad22de89))
* **capture:** bind queues to receiver identity ([efe6a15](https://github.com/euri10/louiselm/commit/efe6a1558c131bdd403faf7f8c93cdf53fdd0ffa))
* **capture:** configure private receiver ([9440eaa](https://github.com/euri10/louiselm/commit/9440eaadc8c37c6ed911b6e2ad7545072cc6bd5d))
* **capture:** deliver optional FCM alerts ([5e60d65](https://github.com/euri10/louiselm/commit/5e60d6590f18dc02a8788744e00550e52125778b))
* **capture:** release and check companion ([98b6f05](https://github.com/euri10/louiselm/commit/98b6f05b2590aa9a81aca276d4eb64427da08f01))
* **config:** require optional feature opt-ins ([e68abfc](https://github.com/euri10/louiselm/commit/e68abfc94e7239613c94fff737c604b277f396ec))
* **push:** migrate addressing to FIDs ([3491658](https://github.com/euri10/louiselm/commit/3491658e55d25274efadd66d5c21412280dd93e2))
* **service:** add Run Park command ([e538f53](https://github.com/euri10/louiselm/commit/e538f53ec8ec26a68f5e86c6f46b71d14e51fbc1))
* **service:** persist expired Run cleanup ([39f64f2](https://github.com/euri10/louiselm/commit/39f64f2217d872cbc0616276029b50a1fb4a42a6))
* **service:** reap expired Beads claims ([9460ece](https://github.com/euri10/louiselm/commit/9460ece3d9bcc538c5a06694bd45486ecc4c4de8))
* **ui:** add cold Park command ([71a6ae3](https://github.com/euri10/louiselm/commit/71a6ae32b8035dd1806ba53d8c07e13dfe690b7a))
* **workflow:** broker bounded Beads work ([849fc67](https://github.com/euri10/louiselm/commit/849fc67714c31b84a9fc6da10d009c7420c7408f))
* **workflow:** enable durable Park reaping ([731b381](https://github.com/euri10/louiselm/commit/731b3811ee0f0db3eedc4834267a3adc0a338cce))
* **workflow:** execute bounded outcomes ([c01f9a8](https://github.com/euri10/louiselm/commit/c01f9a82853b331c26b66049f1024dcced61d6a3))
* **workflow:** implement operator raise/resume for budget Parks ([93db877](https://github.com/euri10/louiselm/commit/93db877402661a649b307df39439d719b6f3a46c))
* **workflow:** persist cold Park resume metadata ([34ff3da](https://github.com/euri10/louiselm/commit/34ff3da94b19d0a3174d351d463dab22568cac5b))
* **workflow:** persist Run generation budget ([5476127](https://github.com/euri10/louiselm/commit/5476127c848737fc8fcfe4c05bc5c3067ea25aec))
* **workflow:** restore Park Run state ([64523ac](https://github.com/euri10/louiselm/commit/64523ac5d0861b22115ce6d460535804330a966c))
* **workflow:** resume durable Parks ([ffeef23](https://github.com/euri10/louiselm/commit/ffeef237a0dc543c54bd455dfe156616ed5e04d3))
* **workflow:** stream Run invalidations ([c65ca9f](https://github.com/euri10/louiselm/commit/c65ca9f2df7be2a865be6c526bd93986fb40694a))


### Bug Fixes

* **attention:** clear durable session focus ([0aea35b](https://github.com/euri10/louiselm/commit/0aea35bfafddfcbd253145098b0bfc0518925f0a))
* **attention:** count paste as activity ([5180db8](https://github.com/euri10/louiselm/commit/5180db84a408e8559b9bddd1aed45ce44d1abdfe))
* **attention:** ignore streamed output for idle ([eef5f88](https://github.com/euri10/louiselm/commit/eef5f88a8145be137e57e364c76fbe1fb43b6263))
* **attention:** isolate broker producer access ([1d1f08c](https://github.com/euri10/louiselm/commit/1d1f08cdd028986e6af21c8a00190c09102f1408))
* **attention:** preserve Park recovery state ([f8de2ed](https://github.com/euri10/louiselm/commit/f8de2ed7639083d51c916840c942ed8912a26180))
* **attention:** reconcile stale Run Park alerts ([f7a2163](https://github.com/euri10/louiselm/commit/f7a2163f0c3a1c04c2a4ce9d416071eb3916b7e2))
* **capture-service:** allow AF_UNIX in the reference systemd unit ([27458e3](https://github.com/euri10/louiselm/commit/27458e3de00633cff8199ed76d97ca115ea6f5c9))
* **capture-service:** make the durable Run reaper actually reap ([c819b27](https://github.com/euri10/louiselm/commit/c819b27e2570eb48904737917736674fbc4ad5c6))
* **capture-service:** reuse mutation identity on ambiguous generate retry ([efc0039](https://github.com/euri10/louiselm/commit/efc0039527124d08c9a319327d1c629397b2e46e))
* **capture:** isolate transcription API key ([bc61aae](https://github.com/euri10/louiselm/commit/bc61aaea42c0b848e4693d87c6fd4a6a87c7455f))
* **capture:** preserve broker identities ([256f0c9](https://github.com/euri10/louiselm/commit/256f0c93f368d45e550b1de0aaffc8cb13758197))
* **capture:** shrink pairing QR ([456031b](https://github.com/euri10/louiselm/commit/456031b1779665fae48a417b1826791c5fa697d0))
* **capture:** tolerate absent broker policy ([6719ebd](https://github.com/euri10/louiselm/commit/6719ebdc65914b0864fa701f068901be7cfa4cdd))
* **pairing:** reduce QR density ([9e194da](https://github.com/euri10/louiselm/commit/9e194da1f3b8c1e946c2d616565dd84560d7db54))
* **park:** show newest Parks first ([dcf87d0](https://github.com/euri10/louiselm/commit/dcf87d0ffb13def4934c6167ec063e76814e16a4))
* **service:** protect Run records ([b0e5605](https://github.com/euri10/louiselm/commit/b0e5605137b3d0ff23ac7e4cdd8c1c6917b54cbb))


### Miscellaneous Chores

* **rust:** enforce strict quality gates ([71fe994](https://github.com/euri10/louiselm/commit/71fe99467fac607c043e5f73bd4d30969c65c851))


### Code Refactoring

* **cli:** use clap for Rust commands ([44f77bc](https://github.com/euri10/louiselm/commit/44f77bcd12eba00e9b10d650c3166a1a3b10cb3a))
