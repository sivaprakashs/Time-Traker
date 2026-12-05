import React, { useEffect, useMemo, useState } from 'react';
import { Loader2 } from 'lucide-react';
import { useToast } from '@/components/ui/toast';
import { MIN_WORK_SUMMARY_LENGTH, validateWorkSummary } from '@/lib/breaks';
import { createManualTimeEntry, updateTimeEntry } from '@/services/api';
import { getISTDateString, utcIsoToISTTimeInput } from '@/lib/timezone';
import { Button } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import type { Project, Task, TimeEntryWithRelations } from '@/types/database';

const NONE_TASK_VALUE = '__none__';
const ADHOC_PROJECT_VALUE = '__adhoc__';

interface TimeEntryFormDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  projects: Project[];
  tasks: Task[];
  /** Target user_id when creating a new manual entry */
  targetUserId: string;
  /** Optional display label when Admin creates/edits for an employee */
  targetUserLabel?: string;
  /** When provided, edits this entry instead of creating a new one */
  editingEntry?: TimeEntryWithRelations | null;
  /** Allows owners/admins to adjust timestamps on completed timer entries */
  canEditCompletedTimestamps?: boolean;
  onSaved: () => Promise<void> | void;
}

export function TimeEntryFormDialog({
  open,
  onOpenChange,
  projects,
  tasks,
  targetUserId,
  targetUserLabel,
  editingEntry = null,
  canEditCompletedTimestamps = false,
  onSaved,
}: TimeEntryFormDialogProps) {
  const { toast } = useToast();

  const [projectId, setProjectId] = useState(ADHOC_PROJECT_VALUE);
  const [taskId, setTaskId] = useState(NONE_TASK_VALUE);
  const [workDate, setWorkDate] = useState(getISTDateString());
  const [startTime, setStartTime] = useState('09:30');
  const [endTime, setEndTime] = useState('11:00');
  const [description, setDescription] = useState('');
  const [saving, setSaving] = useState(false);

  const selectableProjects = useMemo(() => {
    if (!editingEntry) {
      return projects.filter((p) => p.status === 'active');
    }
    return projects.filter((p) => p.status === 'active' || p.id === editingEntry.project_id);
  }, [editingEntry, projects]);

  useEffect(() => {
    if (!open) return;
    if (editingEntry) {
      setProjectId(editingEntry.project_id ?? ADHOC_PROJECT_VALUE);
      setTaskId(editingEntry.task_id ?? NONE_TASK_VALUE);
      setWorkDate(editingEntry.work_date);
      setStartTime(utcIsoToISTTimeInput(editingEntry.started_at) || '09:30');
      setEndTime(utcIsoToISTTimeInput(editingEntry.ended_at) || '10:30');
      setDescription(editingEntry.description || '');
    } else {
      const firstActive = selectableProjects[0]?.id ?? ADHOC_PROJECT_VALUE;
      setProjectId(firstActive);
      setTaskId(NONE_TASK_VALUE);
      setWorkDate(getISTDateString());
      setStartTime('09:30');
      setEndTime('11:00');
      setDescription('');
    }
  }, [editingEntry, open, selectableProjects]);

  const isAdhoc = projectId === ADHOC_PROJECT_VALUE;

  const availableTasks = useMemo(
    () =>
      isAdhoc
        ? []
        : tasks.filter(
            (t) =>
              t.project_id === projectId &&
              (t.status !== 'archived' || t.id === editingEntry?.task_id),
          ),
    [editingEntry?.task_id, isAdhoc, projectId, tasks],
  );

  const summaryCheck = useMemo(
    () => validateWorkSummary(description, 'Work description', MIN_WORK_SUMMARY_LENGTH),
    [description],
  );

  const lockCompletedTimestamps = Boolean(
    editingEntry && editingEntry.entry_type === 'timer' && !canEditCompletedTimestamps,
  );

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!projectId) return;
    if (!summaryCheck.valid) {
      toast({
        title: 'Description too short',
        description: summaryCheck.error || `Minimum ${MIN_WORK_SUMMARY_LENGTH} characters required.`,
        variant: 'error',
      });
      return;
    }
    const resolvedProjectId = isAdhoc ? null : projectId;
    const resolvedTaskId = isAdhoc || taskId === NONE_TASK_VALUE ? null : taskId;
    setSaving(true);
    try {
      if (editingEntry) {
        await updateTimeEntry(editingEntry.id, {
          project_id: resolvedProjectId,
          task_id: resolvedTaskId,
          description: summaryCheck.trimmed,
          ...(lockCompletedTimestamps
            ? {}
            : {
                work_date: workDate,
                start_time: startTime,
                end_time: endTime,
              }),
        });
        toast({ title: 'Time entry updated', variant: 'success' });
      } else {
        await createManualTimeEntry({
          user_id: targetUserId,
          project_id: resolvedProjectId,
          task_id: resolvedTaskId,
          description: summaryCheck.trimmed,
          work_date: workDate,
          start_time: startTime,
          end_time: endTime,
        });
        toast({ title: 'Manual time entry added', variant: 'success' });
      }
      onOpenChange(false);
      await onSaved();
    } catch (err) {
      toast({
        title: editingEntry ? 'Update failed' : 'Could not add entry',
        description: err instanceof Error ? err.message : 'Invalid entry details',
        variant: 'error',
      });
    } finally {
      setSaving(false);
    }
  };

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent>
        <DialogHeader>
          <DialogTitle>{editingEntry ? 'Edit Time Entry' : 'Add Manual Time Entry'}</DialogTitle>
          <DialogDescription>
            {targetUserLabel
              ? `${editingEntry ? 'Update' : 'Log'} IST working hours for ${targetUserLabel}.`
              : `${editingEntry ? 'Update' : 'Log'} completed work with exact IST start and end times.`}
          </DialogDescription>
        </DialogHeader>

        <form onSubmit={handleSubmit} className="space-y-4">
          <div className="space-y-1.5">
            <Label>Project</Label>
            <Select
              value={projectId}
              onValueChange={(val) => {
                setProjectId(val);
                setTaskId(NONE_TASK_VALUE);
              }}
            >
              <SelectTrigger>
                <SelectValue placeholder="Select project" />
              </SelectTrigger>
              <SelectContent>
                {selectableProjects.map((p) => (
                  <SelectItem key={p.id} value={p.id}>
                    {p.name}
                  </SelectItem>
                ))}
                <SelectItem value={ADHOC_PROJECT_VALUE}>
                  No Project (Verbal / Ad-Hoc Work)
                </SelectItem>
              </SelectContent>
            </Select>
          </div>

          {!isAdhoc && (
            <div className="space-y-1.5">
              <Label>Task (Optional)</Label>
              <Select value={taskId} onValueChange={setTaskId}>
                <SelectTrigger>
                  <SelectValue placeholder="Select task" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value={NONE_TASK_VALUE}>No specific task (Project General)</SelectItem>
                  {availableTasks.map((t) => (
                    <SelectItem key={t.id} value={t.id}>
                      {t.title}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>
          )}

          <div className="grid gap-3 sm:grid-cols-3">
            <div className="space-y-1.5">
              <Label htmlFor="entryWorkDate">Work Date (IST)</Label>
              <Input
                id="entryWorkDate"
                type="date"
                required={!lockCompletedTimestamps}
                disabled={lockCompletedTimestamps}
                value={workDate}
                onChange={(e) => setWorkDate(e.target.value)}
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="entryStartTime">Start Time</Label>
              <Input
                id="entryStartTime"
                type="time"
                required={!lockCompletedTimestamps}
                disabled={lockCompletedTimestamps}
                value={startTime}
                onChange={(e) => setStartTime(e.target.value)}
              />
            </div>
            <div className="space-y-1.5">
              <Label htmlFor="entryEndTime">End Time</Label>
              <Input
                id="entryEndTime"
                type="time"
                required={!lockCompletedTimestamps}
                disabled={lockCompletedTimestamps}
                value={endTime}
                onChange={(e) => setEndTime(e.target.value)}
              />
            </div>
          </div>
          {lockCompletedTimestamps && (
            <p className="text-xs text-muted-foreground">
              Timestamps and duration are server-calculated for timer entries and cannot be modified by non-admin users.
            </p>
          )}

          <div className="space-y-1.5">
            <div className="flex items-center justify-between">
              <Label htmlFor="entryDesc">Work Description (min {MIN_WORK_SUMMARY_LENGTH} chars)</Label>
              <span
                className={`text-xs tabular-nums ${
                  summaryCheck.valid ? 'text-emerald-600' : 'text-muted-foreground'
                }`}
              >
                {summaryCheck.length}/{MIN_WORK_SUMMARY_LENGTH}
              </span>
            </div>
            <Input
              id="entryDesc"
              placeholder="Implemented API endpoints and unit tests (min 15 chars)"
              value={description}
              onChange={(e) => setDescription(e.target.value)}
            />
          </div>

          <DialogFooter>
            <Button type="button" variant="outline" onClick={() => onOpenChange(false)}>
              Cancel
            </Button>
            <Button type="submit" disabled={saving || !projectId || !summaryCheck.valid}>
              {saving && <Loader2 className="h-4 w-4 animate-spin" />}
              {editingEntry ? 'Save Changes' : 'Save Entry'}
            </Button>
          </DialogFooter>
        </form>
      </DialogContent>
    </Dialog>
  );
}
