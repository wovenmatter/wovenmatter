import WovenProtocol

/// Both the loopback UI and each machine’s server check this list. A new route
/// (including one meant only for servers or native windows) is private by
/// default. Use protocol types so renamed or removed routes fail the build.
package enum BrowserMethods {
  package static let allowed: Set<String> = [
    Unsubscribe.method, ListMachines.method, SubscribeMachines.method, SubscribeLibrary.method,
    ListProjects.method, UpdateProject.method, OrderProjects.method, UnlinkProjectDevice.method, DeleteProject.method,
    ListDirectories.method, CreateFolder.method, UpdateFolder.method, CheckFolderRepository.method,
    ListSessions.method, StartSession.method, UpdateSession.method, DeleteSession.method,
    SessionItems.method, SessionTranscript.method, SubscribeSession.method, SubscribeRunStates.method,
    SwitchChoices.method, SendTurn.method, ConfigureSession.method, AnswerPrompt.method, InterruptTurn.method,
    ContinueSession.method, MoveSession.method, TakeOverSession.method, SetGoal.method,
    ListRuntimes.method, SubscribeRuntimeOptions.method, ListSettings.method, SetSetting.method,
    ListArtifacts.method, ReadArtifact.method, CreateArtifact.method, WriteArtifact.method,
    UpdateArtifact.method, DeleteArtifact.method, ListArtifactVersions.method, ReadArtifactVersion.method,
    RestoreArtifactVersion.method, EditAppState.method, ListLibraryItems.method, PutContent.method, FetchContent.method,
    ListDatabases.method, CreateDatabase.method, DescribeDatabase.method, QueryDatabase.method,
    ExecuteDatabase.method, DeleteDatabase.method,
    ListSchedules.method, SaveSchedule.method, DeleteSchedule.method,
    GetRuntimeConfiguration.method, ReadStorage.method, ListDictations.method, MoveChannel.method,
    ChannelsCall.method, SubscribeChannels.method, ListSavedChannels.method,
    RenameMachine.method, ListDevices.method, ReadUsage.method, ReadUsageLimits.method, ReadModelPrices.method,
  ]
}
