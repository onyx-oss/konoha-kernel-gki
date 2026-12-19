void susfs_remove_open_redirect(void __user **user_info)
{
        struct st_susfs_open_redirect_remove info = {0};
        struct st_susfs_open_redirect_hlist *entry, *reverse, *tmp_reverse;
        struct {
                struct st_susfs_open_redirect_hlist *forward;
                struct st_susfs_open_redirect_hlist *reverse;
        } *pairs = NULL;
        size_t pair_count = 0;
        size_t pair_index = 0;
        size_t reverse_match_count;
        size_t i;
        int bkt;

        if (copy_from_user(&info,
                           (struct st_susfs_open_redirect_remove __user *)*user_info,
                           sizeof(info))) {
                info.err = -EFAULT;
                goto out_copy_to_user;
        }

        if (!memchr(info.target_pathname, '\0',
                    sizeof(info.target_pathname))) {
                info.err = -ENAMETOOLONG;
                SUSFS_LOGE("Open Redirect REMOVE pathname is not NUL-terminated\n");
                goto out_copy_to_user;
        }

        if (*info.target_pathname == '\0') {
                info.err = -EINVAL;
                SUSFS_LOGE("Open Redirect REMOVE target pathname is empty\n");
                goto out_copy_to_user;
        }

        mutex_lock(&susfs_mutex_lock_open_redirect);

        /*
         * Count matching forward entries first. A target pathname can
         * have stale entries if its inode changed after an earlier ADD.
         */
        hash_for_each(OPEN_REDIRECT_HLIST, bkt, entry, node) {
                if (!entry->reversed_lookup_only &&
                    !strcmp(entry->info.target_pathname,
                            info.target_pathname))
                        pair_count++;
        }

        if (!pair_count) {
                info.err = -ENOENT;
                goto out_unlock;
        }

        pairs = kcalloc(pair_count, sizeof(*pairs), GFP_KERNEL);
        if (!pairs) {
                info.err = -ENOMEM;
                goto out_unlock;
        }

        /*
         * Validate every reverse counterpart before modifying the table.
         * If one pair is inconsistent, leave the complete table untouched.
         */
        hash_for_each(OPEN_REDIRECT_HLIST, bkt, entry, node) {
                if (entry->reversed_lookup_only ||
                    strcmp(entry->info.target_pathname,
                           info.target_pathname))
                        continue;

                reverse = NULL;
                reverse_match_count = 0;

                hash_for_each_possible(OPEN_REDIRECT_HLIST, tmp_reverse,
                                       node, entry->redirected_ino) {
                        if (!tmp_reverse->reversed_lookup_only ||
                            tmp_reverse->target_ino != entry->redirected_ino ||
                            tmp_reverse->target_dev != entry->redirected_dev ||
                            tmp_reverse->redirected_ino != entry->target_ino ||
                            tmp_reverse->redirected_dev != entry->target_dev ||
                            strcmp(tmp_reverse->info.target_pathname,
                                   entry->info.redirected_pathname) ||
                            strcmp(tmp_reverse->info.redirected_pathname,
                                   entry->info.target_pathname))
                                continue;

                        reverse = tmp_reverse;
                        reverse_match_count++;
                }

                if (reverse_match_count != 1) {
                        info.err = -EINVAL;
                        SUSFS_LOGE(
                                "missing or inconsistent reverse entry for REMOVE '%s'\n",
                                info.target_pathname);
                        goto out_unlock;
                }

                /*
                 * A reverse entry must never be paired with more than
                 * one forward entry. This also prevents double deletion
                 * and double free if the table is inconsistent.
                 */
                for (i = 0; i < pair_index; i++) {
                        if (pairs[i].reverse == reverse) {
                                info.err = -EINVAL;
                                SUSFS_LOGE(
                                        "duplicate reverse partner detected for REMOVE '%s'\n",
                                        info.target_pathname);
                                goto out_unlock;
                        }
                }

                if (pair_index >= pair_count) {
                        info.err = -EINVAL;
                        goto out_unlock;
                }

                pairs[pair_index].forward = entry;
                pairs[pair_index].reverse = reverse;
                pair_index++;
        }

        if (pair_index != pair_count) {
                info.err = -EINVAL;
                goto out_unlock;
        }

        /* Both sides of every pair have now been validated. */
        for (i = 0; i < pair_count; i++) {
                hash_del_rcu(&pairs[i].forward->node);
                hash_del_rcu(&pairs[i].reverse->node);
        }

        mutex_unlock(&susfs_mutex_lock_open_redirect);

        /*
         * Wait until all SRCU readers have stopped using removed entries
         * before freeing either side of each pair.
         */
        synchronize_srcu(&susfs_srcu_open_redirect);

        for (i = 0; i < pair_count; i++) {
                SUSFS_LOGI(
                        "removed open redirect target '%s' -> '%s'\n",
                        pairs[i].forward->info.target_pathname,
                        pairs[i].forward->info.redirected_pathname);
                kfree(pairs[i].forward);
                kfree(pairs[i].reverse);
        }

        kfree(pairs);
        info.err = 0;
        goto out_copy_to_user;

out_unlock:
        mutex_unlock(&susfs_mutex_lock_open_redirect);
        kfree(pairs);

out_copy_to_user:
        if (copy_to_user(
                    &((struct st_susfs_open_redirect_remove __user *)*user_info)->err,
                    &info.err, sizeof(info.err)))
                info.err = -EFAULT;

        SUSFS_LOGI("CMD_SUSFS_REMOVE_OPEN_REDIRECT -> ret: %d\n", info.err);
}
