function tests = testMotionRollback
% Test retained motion in both entry scripts using synthetic inputs only.
% Run with runtests('tests/testMotionRollback.m'). Temporary fixtures own all outputs.
tests = functiontests(localfunctions);
end

function setupOnce(testCase)
repo = fileparts(fileparts(mfilename('fullpath')));
testCase.TestData.repo = repo;
testCase.applyFixture(matlab.unittest.fixtures.PathFixture(fullfile(repo, 'Functions'), 'IncludingSubfolders', true));
fixture = testCase.applyFixture(matlab.unittest.fixtures.TemporaryFolderFixture);
testCase.TestData.root = fixture.Folder;
stubFolder = fullfile(fixture.Folder, 'stubs');
mkdir(stubFolder);
testCase.TestData.stubFolder = stubFolder;
oldVisibility = get(groot, 'DefaultFigureVisible');
oldRandomState = rng;
testCase.addTeardown(@()set(groot, 'DefaultFigureVisible', oldVisibility));
testCase.addTeardown(@()rng(oldRandomState));
testCase.addTeardown(@()close('all', 'force'));
set(groot, 'DefaultFigureVisible', 'off');

% Supply preprocessed locations and controlled clusters; fitting, waveform
% interpolation, early stopping, output saving and shank merging stay real.
writeStub(stubFolder, 'preprocessSpikeInfo', {
    'function spikes = preprocessSpikeInfo(s, spikes, varargin)'
    'mkdir(fullfile(s.output_folder, ''Figures''));'
    'end'});
writeStub(stubFolder, 'computeAllSimilarityMatrix', {
    'function [similarities, names] = computeAllSimilarityMatrix(~, waveforms, varargin)'
    'similarities = zeros(size(waveforms,1)); names = {''Waveform''};'
    'end'});
writeStub(stubFolder, 'iterativeClustering', {
    'function [clusters, labels, similarity, all_similarity, weights, threshold, good, order] = iterativeClustering(s, ~, values, ~, pairs, varargin)'
    'file = fullfile(s.output_folder, ''test_calls.mat''); call = 0;'
    'if isfile(file), previous = load(file); call = previous.call; end'
    'call = call + 1; save(file, ''call'');'
    'count = s.test_match_counts(min(call, numel(s.test_match_counts)));'
    'n = size(values,1); clusters = eye(n) == 1; labels = (1:n)'';'
    'for k=1:count, clusters(2*k-1,2*k)=true; clusters(2*k,2*k-1)=true; labels(2*k)=labels(2*k-1); end'
    '[~,~,labels] = unique(labels); similarity = double(clusters);'
    'all_similarity = similarity(sub2ind([n,n], pairs(:,1), pairs(:,2)));'
    'weights = 1; threshold = .5; good = clusters; order = 1:n;'
    'end'});
writeStub(stubFolder, 'overviewResults', {
    'function overviewResults(varargin)'
    'end'});
testCase.applyFixture(matlab.unittest.fixtures.PathFixture(stubFolder));
end

function testEntryPoints(testCase)
for multi = [false, true]
    for saveIntermediate = [false, true]
        for counts = {[2,2], [2,3,2]}
            checkRun(testCase, multi, saveIntermediate, counts{1});
        end
    end
end
end

function checkRun(testCase, multi, saveIntermediate, counts)
repo = testCase.TestData.repo;
folder = tempname(testCase.TestData.root);
mkdir(folder);
s = jsonc.jsoncDecode(fileread(fullfile(repo, 'settings.json')));
s.output_folder = fullfile(folder, 'output');
s.path_to_data = fullfile(folder, 'input.mat');
s.n_jobs = 0;
s.save_intermediate_results = saveIntermediate;
s.save_intermediate_figures = false;
s.sharedMotion.enabled = false;
s.motionEstimation.features = {{'Waveform'}};
s.motionEstimation.max_distance = 1000;
s.motionEstimation.max_iter = numel(counts);
s.motionEstimation.repeat_last_feature_set = true;
s.motionEstimation.stop_early = true;
s.motionEstimation.compute_ci = false;
s.waveformCorrection.path_to_motion = '';
s.waveformCorrection.linear_correction = false;
s.waveformCorrection.n_templates = 1;
s.clustering.features = {'Waveform'};
s.clustering.max_distance = 15;
s.test_match_counts = counts;
rng(42, 'twister');
nShanks = 1 + multi;
channelLocations = [repelem([0;250],4), repmat((0:3)'*160,2,1)];
depths = [100,120,200,222,300,340,400,441];
spikeInfo = struct([]);
for k = 1:8*nShanks
    shank = ceil(k/8);
    spikeInfo(k).Waveform = randn(8,12);
    spikeInfo(k).Location = [(shank-1)*250, depths(mod(k-1,8)+1), 0];
    spikeInfo(k).SessionIndex = mod(k-1,2)+1;
    spikeInfo(k).Session = num2str(spikeInfo(k).SessionIndex);
    spikeInfo(k).Kcoords = repelem([1;2],4);
    spikeInfo(k).Channel = (shank-1)*4+1;
    spikeInfo(k).Xcoords = channelLocations(:,1);
    spikeInfo(k).Ycoords = channelLocations(:,2);
end
save(s.path_to_data, 'spikeInfo');
settingsPath = fullfile(folder, 'settings.json');
writeText(settingsPath, jsonencode(s));
if multi, entry = 'mainDANT_MultiShank.m'; else, entry = 'mainDANT.m'; end
source = fileread(fullfile(repo, entry));
% Run the complete entry script. Only setup paths are changed in this copy.
source = strrep(source, 'path_DANT = ''.\DANT'';', ['path_DANT = ' quotePath(repo) ';']);
source = strrep(source, 'path_settings = ''.\settings.json'';', ['path_settings = ' quotePath(settingsPath) ';']);
setupLine = 'addpath(genpath(fullfile(path_DANT, ''Functions'')));';
source = strrep(source, setupLine, [setupLine newline 'addpath(' quotePath(testCase.TestData.stubFolder) ');']);
scriptPath = fullfile(folder, 'runMain.m');
writeText(scriptPath, source);
evalc('[finalMotion, finalOutput] = executeEntry(scriptPath);');

for shank = 1:nShanks
    localSettings = s;
    if multi, localSettings.output_folder = fullfile(s.output_folder, ['Shank' num2str(shank)]); end
    output = load(fullfile(localSettings.output_folder, 'Output.mat'));
    waveforms = load(fullfile(localSettings.output_folder, 'Waveforms.mat'));
    history = load(fullfile(localSettings.output_folder, 'resultIter.mat'));
    motion = output.Output.Motion;
    testCase.verifyEqual(numel(history.resultIter), numel(counts)-2);
    if numel(counts) == 2
        testCase.verifyEqual(motion.Constant, [0,0]);
    else
        testCase.verifyEqual(motion, history.resultIter(end).Motion);
        testCase.verifyEqual(diff(motion.Constant), 21, 'AbsTol', 1e-4);
    end
    if shank == nShanks, testCase.verifyEqual(motion, finalMotion); end
    testCase.verifyEqual(motion, finalOutput.Motion(shank));
    motionFile = fullfile(localSettings.output_folder, 'Motion.mat');
    testCase.verifyEqual(isfile(motionFile), saveIntermediate);
    if saveIntermediate
        saved = load(motionFile);
        testCase.verifyEqual(saved.Motion, motion);
    end
    spikes = spikeInfo((shank-1)*8+(1:8));
    raw = permute(cat(3,spikes.Waveform), [3,1,2]);
    sessions = [spikes.SessionIndex]; locations = cat(1,spikes.Location);
    evalc('expectedWaveforms = computeCorrectedWaveforms(localSettings, raw, channelLocations, sessions, locations, motion);');
    testCase.verifyEqual(waveforms.waveforms_corrected, expectedWaveforms);
    expectedPairs = getNearbyPairs(s.clustering.max_distance, sessions, locations, motion);
    testCase.verifyEqual(output.Output.SimilarityPairs, expectedPairs);
end
close all force;
end

function [Motion, Output] = executeEntry(scriptPath)
run(scriptPath);
end

function value = quotePath(value)
value = ['''' strrep(value, '''', '''''') ''''];
end

function writeStub(folder, name, lines)
writeText(fullfile(folder, [name '.m']), strjoin(lines, newline));
end

function writeText(file, value)
fid = fopen(file, 'w', 'n', 'UTF-8');
cleanup = onCleanup(@()fclose(fid));
fprintf(fid, '%s', value);
end
