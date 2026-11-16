% MAINDANT_MULTISHANK  Track units within shanks with optional shared motion.
% Reads settings and spikeInfo; writes merged results and Shank<ID> outputs
% under output_folder. SharedMotion stores the optional common initialization.
% Manual motion takes precedence; failed shared estimates use the original schedule.

% Set the path to DANT and settings
path_DANT = '.\DANT'; % The path where DANT is installed
path_settings = '.\settings.json'; % Please make sure the settings in the file are accurate

addpath(path_DANT);
addpath(genpath(fullfile(path_DANT, 'Functions')));

user_settings = jsonc.jsoncDecode(fileread(path_settings)); % Read the settings
output_folder = user_settings.output_folder;
path_to_data = user_settings.path_to_data;
tic_start = tic;

%% Run DANT
% load the data
fprintf('Loading %s...\n', path_to_data);
load(path_to_data);

[shared_settings, additional_features] = getSharedMotionSettings(user_settings, spikeInfo);
spikeInfo = preprocessSpikeInfo(user_settings, spikeInfo, additional_features);

% read the shank ID of each unit
shanks_data = arrayfun(@(x)x.Kcoords(x.Channel), spikeInfo);
shankIDs = unique(shanks_data);
original_settings = user_settings;
shared_Motion = [];
if ~isempty(shared_settings)
    [shared_Motion, shared_success] = estimateSharedMotion(shared_settings, path_DANT, spikeInfo, shanks_data);
    if shared_success && isfield(user_settings.motionEstimation, 'features_after_shared')
        user_settings.motionEstimation.features = user_settings.motionEstimation.features_after_shared;
    end
    if ~shared_success
        shared_Motion = [];
    end
end

% fetch stop_early setting safely
if isfield(user_settings.motionEstimation, 'stop_early')
    stop_early = user_settings.motionEstimation.stop_early;
else
    stop_early = false;
end

% run DANT in each shank individually
for i_shank = 1:length(shankIDs)
    % reload the data and only consider the current shank
    shankID = shankIDs(i_shank);
    idx_units = find(shanks_data == shankID);
    spikeInfoShank = spikeInfo(idx_units);
    
    % set the new output folders for each shank
    user_settings.output_folder = fullfile(output_folder, ['Shank', num2str(shankID)]);
    if ~exist(fullfile(user_settings.output_folder), 'dir')
        mkdir(fullfile(user_settings.output_folder));
    end   
    if ~exist(fullfile(user_settings.output_folder, 'Figures'), 'dir')
        mkdir(fullfile(user_settings.output_folder, 'Figures'));
    end

    % get necessary information
    sessions = [spikeInfoShank.SessionIndex];
    channel_locations = [spikeInfoShank(1).Xcoords, spikeInfoShank(1).Ycoords];
    channel_shanks = spikeInfoShank(1).Kcoords(:);
    locations = cat(1, spikeInfoShank.Location);
    [ISI_features, AutoCorr_features, PETH_features] = getAllFeatures(spikeInfoShank);
    waveforms_all = cat(3, spikeInfoShank.Waveform);
    waveforms_all = permute(waveforms_all, [3,1,2]);
    
    % motion estimation
    [features_all_motion_estimation, n_iter_motion_estimation] = getMotionFeatureSets(user_settings);
   
    % initialize waveform correction
    [waveforms_corrected, initial_Motion] = initializeMotion( ...
        user_settings,...
        waveforms_all,...
        sessions,...
        channel_locations,...
        locations, shared_Motion);
    Motion = initial_Motion;

    resultIter = struct();
    for i_iter = 1:n_iter_motion_estimation
        % find nearby pairs
        max_distance = user_settings.motionEstimation.max_distance;
        idx_unit_pairs = getNearbyPairs(max_distance, sessions, locations, Motion);
        
        % compute similarity matrix 
        idx_feature_set = min(i_iter, length(features_all_motion_estimation));
        feature_names = features_all_motion_estimation{idx_feature_set}';
        [similarity_matrix_all, feature_names_all] = computeAllSimilarityMatrix( ...
            user_settings, waveforms_corrected, channel_locations, ISI_features, AutoCorr_features, PETH_features, feature_names, idx_unit_pairs, channel_shanks);
    
        % iterative HDBSCAN
        idx_features = cellfun(@(x)find(strcmpi(feature_names_all, x)), feature_names);
        [hdbscan_matrix, idx_cluster_hdbscan, similarity_matrix, ~, weights, similarity_thres] = ...
            iterativeClustering(user_settings, path_DANT, similarity_matrix_all(:,:,idx_features), feature_names, idx_unit_pairs, sessions);
        
        % count unique matched unit pairs
        num_matches = nnz(triu(hdbscan_matrix, 1));
        fprintf('[Shank %d - Iteration %d] Found %d matched unit pairs.\n', shankID, i_iter, num_matches);
    
        % stop early if the new motion estimate yields fewer or equal matches
        if stop_early && i_iter > 1 
            if num_matches <= resultIter(i_iter-1).NumMatches
                fprintf('[Shank %d - Iteration %d] Match number decreased or stagnated (%d to %d)! Motion correction ends now.\n',...
                    shankID, i_iter, resultIter(i_iter-1).NumMatches, num_matches);
                
                if i_iter == 2
                    % revert to initial baseline if the first correction failed
                    Motion = initial_Motion;
                    resultIter = struct([]); % Clear iteration history
                else
                    % revert to the last successful motion state (two iterations ago)
                    Motion = resultIter(i_iter-2).Motion;
                    resultIter = resultIter(1:i_iter-2); 
                end
                
                % recompute waveforms using the reverted optimal motion
                waveforms_corrected = computeCorrectedWaveforms(user_settings, waveforms_all, channel_locations, sessions, locations, Motion);
                break;
            end
        end

        % compute drift
        Motion = computeMotion(user_settings, similarity_matrix, hdbscan_matrix, idx_unit_pairs, similarity_thres, sessions, locations);

        % save the result from this iteration
        resultIter(i_iter).FeatureNames = feature_names;
        resultIter(i_iter).Weights = weights;
        resultIter(i_iter).NumMatches = num_matches;
        resultIter(i_iter).IdxClusters = idx_cluster_hdbscan;
        resultIter(i_iter).Motion = Motion;
    
        % compute corrected waveforms and save to Waveforms.mat
        waveforms_corrected = computeCorrectedWaveforms(user_settings, waveforms_all, channel_locations, sessions, locations, Motion);
    end

    % Save the retained motion, including any early-stop rollback.
    if user_settings.save_intermediate_results
        save(fullfile(user_settings.output_folder, 'Motion.mat'), 'Motion', '-nocompression', '-v7.3');
    end

    % save the intermediate result
    save(fullfile(user_settings.output_folder, 'resultIter.mat'), 'resultIter', '-nocompression', '-v7.3');
    
    % final clustering
    % find nearby pairs
    max_distance = user_settings.clustering.max_distance;
    idx_unit_pairs = getNearbyPairs(max_distance, sessions, locations, Motion);
    
    % compute similarity matrix
    feature_names = user_settings.clustering.features';
    [similarity_matrix_all, feature_names_all] = computeAllSimilarityMatrix( ...
        user_settings, waveforms_corrected, channel_locations, ISI_features, AutoCorr_features, PETH_features, feature_names, idx_unit_pairs, channel_shanks);
    
    % iterative HDBSCAN
    idx_features = cellfun(@(x)find(strcmpi(feature_names_all, x)), feature_names);
    [hdbscan_matrix, idx_cluster_hdbscan, similarity_matrix, similarity_all, weights, thres, good_matches_matrix, leafOrder] = ...
        iterativeClustering(user_settings, path_DANT, similarity_matrix_all(:,:,idx_features), feature_names, idx_unit_pairs, sessions);
    
    % auto-curate the result
    [hdbscan_matrix_curated, idx_cluster_hdbscan_curated, curation_pairs, curation_types, curation_type_names, num_removal] = autoCuration(...
        user_settings, hdbscan_matrix, idx_cluster_hdbscan, good_matches_matrix, ...
        sessions, similarity_matrix);
    
    % save the final output
    Output = saveToOutput(user_settings, spikeInfoShank,...
        idx_cluster_hdbscan_curated, hdbscan_matrix_curated, locations, leafOrder, ...
        similarity_matrix, similarity_all, idx_unit_pairs, feature_names, weights, thres, good_matches_matrix,...
        sessions, Motion, idx_units, tic_start, ...
        curation_pairs, curation_types, curation_type_names, num_removal);

    % save the corrected waveforms
    save(fullfile(user_settings.output_folder, 'Waveforms.mat'),...
        'waveforms_corrected', '-nocompression', '-v7.3');

    % save the similarity matrix
    if user_settings.save_intermediate_results
        save(fullfile(user_settings.output_folder, 'SimilarityMatrix.mat'), 'similarity_matrix_all', 'feature_names_all', '-nocompression', '-v7.3');
    end
    
    % plot the result
    overviewResults(user_settings, Output);
end

% Combine the Output
Output = mergeOutput(original_settings, spikeInfo, shanks_data, output_folder);

